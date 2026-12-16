# Local display settings only. Launch validation remains in the provider runtime.
function Read-CodexLauncherJson {
    param([string]$Path)
    try {
        if ([IO.File]::Exists($Path)) { return [IO.File]::ReadAllText($Path) | ConvertFrom-Json }
    } catch { }
    return $null
}

function New-CodexLauncherSavedRegion {
    param([string]$Id)
    $country=$Id.Substring(7).ToUpperInvariant()
    $label=switch($country){'US'{'美国'};'JP'{'日本'};'SG'{'新加坡'};'HK'{'中国香港'};'TW'{'中国台湾'};default{$country}}
    [pscustomobject]@{
        Id=$Id; EnvironmentId=$Id; Label=('365VPN · '+$label); Source='365vpn'; Region=$label
        Description=($label+' · 独立代理'); Summary='启动时核验线路并匹配时区'
        ExpectedCountry=$country; TimeZone=''; IsSelectable=$true
    }
}

function Get-CodexLauncherSavedView {
    param([Parameter(Mandatory=$true)][string]$ProfileDir)
    if($script:CodexAssistantPortableRoot){return (Get-PortableLauncherView -ProfileDir $ProfileDir)}
    $profile=[IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
    $root=Join-Path $profile 'clash-runtime'
    $catalog=Read-CodexLauncherJson (Join-Path $root 'catalog-cache.json')
    $state=Read-CodexLauncherJson (Join-Path $root 'environments.json')
    if ($null -eq $state.environments) { $state=[pscustomobject]@{environments=[pscustomobject]@{}} }
    $view=Read-CodexLauncherJson (Join-Path $root 'launcher-view.json')
    if ($view.schema_version -ne 1 -or $view.profile_dir -ine $profile) { $view=$null }
    $rows=@($catalog.candidates | Where-Object { $_.EnvironmentId -match '^(ea-us|ytoo-us-02|365vpn-[a-z]{2})$' })
    $hasCatalog=[bool]$rows.Count
    if (-not $rows.Count) {
        $presets=Read-CodexLauncherJson (Join-Path $PSScriptRoot '..\clash\presets.json')
        $rows=@($presets.environments | ForEach-Object {
            [pscustomobject]@{
                Id=$_.id;EnvironmentId=$_.id;Label=$_.label;Source='clash';Region='美国'
                Description=$_.summary;Summary=$_.summary;ExpectedCountry=$_.country
                TimeZone=$_.initial_timezone;IsSelectable=$true
            }
        })
    }
    $savedIds=@('365vpn-us','365vpn-sg','365vpn-jp')+@($state.environments.PSObject.Properties.Name)+@($view.selected_id,$view.region_id)
    foreach($id in $savedIds) {
        if ($id -match '^365vpn-[a-z]{2}$' -and -not @($rows|Where-Object EnvironmentId -eq $id).Count) {
            $rows+=New-CodexLauncherSavedRegion $id
        }
    }
    $selected=if($view){$view.selected_id}elseif($state.selected_id){$state.selected_id}else{'ea-us'}
    $source=if($view.source -in @('clash','365vpn')){$view.source}elseif($selected -like '365vpn-*'){'365vpn'}else{'clash'}
    $region=if($view.region_id){$view.region_id}elseif($selected -like '365vpn-*'){$selected}else{'365vpn-us'}
    $clash=if($view.clash_id){$view.clash_id}elseif($source -eq 'clash' -and $selected -notlike '365vpn-*'){$selected}
    $selected=if($source -eq '365vpn'){$region}else{$clash}
    $candidates=@($rows | ForEach-Object {
        $id=$_.EnvironmentId
        $saved=$state.environments.PSObject.Properties[$id].Value
        $native=$id -like '365vpn-*'
        $selectable=if($null -ne $_.IsSelectable){[bool]$_.IsSelectable}else{$true}
        [pscustomobject]@{
            Id=$id;EnvironmentId=$id;Label=$_.Label;Source=$(if($native){'365vpn'}else{'clash'});Region=$_.Region
            Description=$_.Description;Summary=$_.Summary;ExpectedCountry=$_.ExpectedCountry
            TimeZone=$(if($saved.timezone){$saved.timezone}else{$_.TimeZone})
            GeoIpText=$(if($saved.ip){$saved.ip}else{'待检测'})
            GeoLocation=$(if($saved.location){$saved.location}elseif($_.Region){$_.Region+' · 待检测'}else{'美国 · 待检测'})
            PortText='启动时自动分配';IsSelectable=$selectable
            StatusText=$(if(-not $selectable){'配置待刷新'}elseif($saved.timezone){'已关联时区'}else{'启动时核验'})
            StatusBrush=$(if($selectable){'#53657A'}else{'#9A5700'});IsPreferred=($id -eq $selected)
        }
    })
    $version=if($view.version -match '^[0-9][A-Za-z0-9._+-]*$'){[string]$view.version}else{''}
    [pscustomobject]@{Candidates=$candidates;SelectedId=$selected;Source=$source;ClashId=$clash;RegionId=$region;Version=$version;HasSavedCatalog=$hasCatalog}
}

function Save-CodexLauncherView {
    param([Parameter(Mandatory=$true)][string]$ProfileDir,[string]$SelectedId,[string]$Source,[string]$RegionId,[string]$Version,[string]$ClashId)
    $profile=[IO.Path]::GetFullPath($ProfileDir).TrimEnd('\')
    $root=Join-Path $profile 'clash-runtime'
    [void][IO.Directory]::CreateDirectory($root)
    $path=Join-Path $root 'launcher-view.json'
    $pending=$path+'.'+[Guid]::NewGuid().ToString('N')+'.pending'
    if($Source -eq 'clash' -and $SelectedId){$ClashId=$SelectedId}
    $data=[ordered]@{schema_version=1;profile_dir=$profile;selected_id=$SelectedId;source=$Source;clash_id=$ClashId;region_id=$RegionId;version=$Version}
    try {
        [IO.File]::WriteAllText($pending,($data|ConvertTo-Json),(New-Object Text.UTF8Encoding($false)))
        if([IO.File]::Exists($path)){[IO.File]::Replace($pending,$path,[NullString]::Value)}else{[IO.File]::Move($pending,$path)}
    } finally {if([IO.File]::Exists($pending)){[IO.File]::Delete($pending)}}
}
