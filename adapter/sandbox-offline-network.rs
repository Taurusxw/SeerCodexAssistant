// Per-profile offline network policy, independent of Windows Firewall profiles.
// Soft permits cover only upstream-approved loopback traffic. Other WFP
// providers and the upstream ICMP/DNS/SMB filters retain their blocking decisions.
use super::*;
use windows_sys::Win32::NetworkManagement::WindowsFilteringPlatform::*;
use windows_sys::Win32::Networking::WinSock::IPPROTO_TCP;

const NETWORK_SUBLAYER: GUID = GUID::from_u128(@SUBLAYER_GUID@);
const FILTER_BASE: u128 = @FILTER_BASE@;

pub(crate) fn install(account: &str, proxy_ports: &[u16], allow_local_binding: bool) -> Result<()> {
    let engine = Engine::open(INFINITE)?;
    let mut transaction = engine.begin_transaction()?;
    ensure_provider(engine.handle)?;
    ensure_network_sublayer(engine.handle)?;
    clear_filters(engine.handle)?;
    let user = UserMatchCondition::for_account(account)?;
    let loopback = LoopbackAddresses::new();
    let mut index = 0_u128;
    let mut ports = proxy_ports.iter().copied().filter(|p| *p != 0).collect::<Vec<_>>();
    ports.sort_unstable();
    ports.dedup();

    for (v6, connect, accept) in [
        (false, FWPM_LAYER_ALE_AUTH_CONNECT_V4, FWPM_LAYER_ALE_AUTH_RECV_ACCEPT_V4),
        (true, FWPM_LAYER_ALE_AUTH_CONNECT_V6, FWPM_LAYER_ALE_AUTH_RECV_ACCEPT_V6),
    ] {
        // The account is blocked in both directions except for explicit loopback
        // permits. A filter in this sublayer cannot affect another account.
        for layer in [connect, accept] {
            let mut conditions = build_conditions(&[ConditionSpec::User], &user);
            add_network_filter(engine.handle, &mut index, layer, &mut conditions, false)?;
        }
        let mut inbound = build_conditions(&[ConditionSpec::User], &user);
        inbound.push(loopback.condition(v6));
        add_network_filter(engine.handle, &mut index, accept, &mut inbound, true)?;

        if allow_local_binding {
            let mut conditions = build_conditions(&[ConditionSpec::User], &user);
            conditions.push(loopback.condition(v6));
            add_network_filter(engine.handle, &mut index, connect, &mut conditions, true)?;
        } else {
            for port in &ports {
                let mut conditions = build_conditions(
                    &[ConditionSpec::User, ConditionSpec::Protocol(IPPROTO_TCP as u8),
                      ConditionSpec::RemotePort(*port)], &user);
                conditions.push(loopback.condition(v6));
                add_network_filter(engine.handle, &mut index, connect, &mut conditions, true)?;
            }
        }
    }
    transaction.commit()
}

pub(super) fn remove(engine: HANDLE) -> Result<()> {
    clear_filters(engine)?;
    let result = unsafe { FwpmSubLayerDeleteByKey0(engine, &NETWORK_SUBLAYER) };
    ensure_success_or(result, "FwpmSubLayerDeleteByKey0(offline)",
        &[FWP_E_SUBLAYER_NOT_FOUND as u32, FWP_E_NOT_FOUND as u32])
}

fn ensure_network_sublayer(engine: HANDLE) -> Result<()> {
    let name = to_wide(OsStr::new("Seer Codex @NAMESPACE@ offline network"));
    let mut provider_key = PROVIDER_KEY;
    let mut sublayer: FWPM_SUBLAYER0 = unsafe { zeroed() };
    sublayer.subLayerKey = NETWORK_SUBLAYER;
    sublayer.displayData.name = name.as_ptr() as *mut _;
    sublayer.flags = FWPM_SUBLAYER_FLAG_PERSISTENT;
    sublayer.providerKey = &mut provider_key;
    sublayer.weight = 0x8000;
    let result = unsafe { FwpmSubLayerAdd0(engine, &sublayer, null_mut()) };
    ensure_success_or(result, "FwpmSubLayerAdd0(offline)", &[FWP_E_ALREADY_EXISTS as u32])
}

fn same_guid(a: &GUID, b: &GUID) -> bool {
    a.data1 == b.data1 && a.data2 == b.data2 && a.data3 == b.data3 && a.data4 == b.data4
}

fn clear_filters(engine: HANDLE) -> Result<()> {
    // Enumerate only this profile's provider and remove only our own sublayer.
    // This also removes obsolete proxy-port permits on each atomic replacement.
    for layer in [FWPM_LAYER_ALE_AUTH_CONNECT_V4, FWPM_LAYER_ALE_AUTH_CONNECT_V6,
                  FWPM_LAYER_ALE_AUTH_RECV_ACCEPT_V4, FWPM_LAYER_ALE_AUTH_RECV_ACCEPT_V6] {
        let mut provider_key = PROVIDER_KEY;
        let mut template: FWPM_FILTER_ENUM_TEMPLATE0 = unsafe { zeroed() };
        template.providerKey = &mut provider_key;
        template.layerKey = layer;
        template.enumType = FWP_FILTER_ENUM_OVERLAPPING;
        template.actionMask = u32::MAX;
        template.flags = FWP_FILTER_ENUM_FLAG_INCLUDE_DISABLED;
        let mut handle = HANDLE::default();
        ensure_success(unsafe { FwpmFilterCreateEnumHandle0(engine, &template, &mut handle) },
            "FwpmFilterCreateEnumHandle0(offline)")?;
        let result = (|| -> Result<Vec<GUID>> {
            let mut keys = Vec::new();
            loop {
                let mut entries: *mut *mut FWPM_FILTER0 = null_mut();
                let mut count = 0_u32;
                ensure_success(unsafe { FwpmFilterEnum0(engine, handle, 128, &mut entries, &mut count) },
                    "FwpmFilterEnum0(offline)")?;
                if count != 0 {
                    for pointer in unsafe { std::slice::from_raw_parts(entries, count as usize) } {
                        let filter = unsafe { &**pointer };
                        if same_guid(&filter.subLayerKey, &NETWORK_SUBLAYER) {
                            keys.push(filter.filterKey);
                        }
                    }
                }
                if !entries.is_null() {
                    unsafe { FwpmFreeMemory0(&mut entries as *mut _ as *mut *mut std::ffi::c_void) };
                }
                if count == 0 { break; }
            }
            Ok(keys)
        })();
        unsafe { FwpmFilterDestroyEnumHandle0(engine, handle) };
        for key in result? { delete_filter_if_present(engine, &key)?; }
    }
    Ok(())
}

struct LoopbackAddresses {
    v4: FWP_V4_ADDR_AND_MASK,
    v6: FWP_V6_ADDR_AND_MASK,
}
impl LoopbackAddresses {
    fn new() -> Self {
        let mut address = [0_u8; 16];
        address[15] = 1;
        Self {
            v4: FWP_V4_ADDR_AND_MASK { addr: 0x7f00_0000, mask: 0xff00_0000 },
            v6: FWP_V6_ADDR_AND_MASK { addr: address, prefixLength: 128 },
        }
    }
    fn condition(&self, v6: bool) -> FWPM_FILTER_CONDITION0 {
        FWPM_FILTER_CONDITION0 {
            fieldKey: FWPM_CONDITION_IP_REMOTE_ADDRESS,
            matchType: FWP_MATCH_EQUAL,
            conditionValue: if v6 {
                FWP_CONDITION_VALUE0 { r#type: FWP_V6_ADDR_MASK,
                    Anonymous: FWP_CONDITION_VALUE0_0 {
                        v6AddrMask: &self.v6 as *const _ as *mut _ } }
            } else {
                FWP_CONDITION_VALUE0 { r#type: FWP_V4_ADDR_MASK,
                    Anonymous: FWP_CONDITION_VALUE0_0 {
                        v4AddrMask: &self.v4 as *const _ as *mut _ } }
            },
        }
    }
}

fn add_network_filter(engine: HANDLE, index: &mut u128, layer: GUID,
    conditions: &mut [FWPM_FILTER_CONDITION0], permit: bool) -> Result<()> {
    *index += 1;
    let name = to_wide(OsStr::new(if permit {
        "Seer Codex @NAMESPACE@ approved loopback"
    } else {
        "Seer Codex @NAMESPACE@ offline block"
    }));
    let mut provider_key = PROVIDER_KEY;
    let mut filter: FWPM_FILTER0 = unsafe { zeroed() };
    filter.filterKey = GUID::from_u128(FILTER_BASE + *index);
    filter.displayData.name = name.as_ptr() as *mut _;
    // No CLEAR_ACTION_RIGHT: permits are soft, so other providers can block.
    filter.flags = FWPM_FILTER_FLAG_PERSISTENT;
    filter.providerKey = &mut provider_key;
    filter.layerKey = layer;
    filter.subLayerKey = NETWORK_SUBLAYER;
    filter.weight = FWP_VALUE0 { r#type: FWP_UINT8,
        Anonymous: FWP_VALUE0_0 { uint8: if permit { 15 } else { 0 } } };
    filter.numFilterConditions = conditions.len() as u32;
    filter.filterCondition = conditions.as_mut_ptr();
    filter.action.r#type = if permit { FWP_ACTION_PERMIT } else { FWP_ACTION_BLOCK };
    let result = unsafe { FwpmFilterAdd0(engine, &filter, null_mut(), null_mut()) };
    ensure_success(result, "FwpmFilterAdd0(offline)")
}
