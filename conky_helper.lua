--[[
# Gamer's Minimalist Conky 1.65
# Author : mendres
# Release date : 28 October 2026
# Tested on : openSUSE Tumbleweed - GNOME Desktop
# Feel free to modify this script!
]]

local SENSORS_BIN = '/usr/bin/sensors'
local AMDGPU_TOP_PATH = '/tmp/amdgpu_top.tmp'
local VERSION_ID_PATH = '/tmp/version_id.tmp'
local RESOLV_PATH = '/etc/resolv.conf'
local REFRESH_IN_SECONDS = 60

local last_sensors_refresh_second = -1
local last_periodic_refresh = 0

local function fopen(path)
    local file = io.open(path, 'r')
    if not file then
        return nil
    end
    local content = file:read('*a') or ''
    file:close()
    return content
end

local function popen(cmd)
    local process = io.popen(cmd)
    if not process then
        return ''
    end
    local output = process:read('*a') or ''
    process:close()
    return output
end

local function reader(data, field)
    return function()
        return data[field]
    end
end

local function trim(text)
    if not text then
        return ''
    end
    return (text:gsub('^%s+', ''):gsub('%s+$', ''))
end

local function unquote(text)
    text = trim(text or '')
    text = text:gsub('^"', '')
    text = text:gsub('"$', '')
    return trim(text)
end

local function indexed(list, index)
    index = tonumber(index) or 1
    index = math.floor(index)
    if index < 1 then
        index = 1
    end
    local value
    if type(list) == 'table' then
        value = list[index]
    end
    return value or ''
end

local version = {
    os_pretty_name = '',
    snapshot_version = '',
    latest_snapshot_version = '',
    is_latest_snapshot_version = '1',
}

local function version_refresh()
    version.os_pretty_name = ''
    version.snapshot_version = ''
    version.latest_snapshot_version = trim(fopen(VERSION_ID_PATH) or '')
    version.is_latest_snapshot_version = '1'

    local os_release = fopen('/etc/os-release')
    if os_release then
        for line in os_release:gmatch('[^\r\n]+') do
            local key, value = line:match('^%s*([%w_]+)%s*=%s*(.*)$')

            if key == 'PRETTY_NAME' and value then
                version.os_pretty_name = unquote(value)
            end

            if key == 'VERSION_ID' and value then
                local version_id_text = unquote(value)
                local snapshot_version = version_id_text:match('^(%d+)$')
                    or version_id_text:match('(%d+)')
                if snapshot_version then
                    version.snapshot_version = snapshot_version
                end
            end

            if version.os_pretty_name ~= '' and version.snapshot_version ~= '' then
                break
            end
        end
    end

    local snapshot_version = tonumber(version.snapshot_version)
    local latest_snapshot_version = tonumber(version.latest_snapshot_version)
    if snapshot_version and latest_snapshot_version then
        if snapshot_version >= latest_snapshot_version then
            version.is_latest_snapshot_version = '1'
        else
            version.is_latest_snapshot_version = '0'
        end
    end
end

local sensors = {
    tctl = '',
    junction = '',
    fan2 = '',
    fan1 = '',
    ppt = '',
    in0 = '',
    vddgfx = '',
    composite = '',
    cpu_temperature = nil,
    gpu_temperature = nil,
}

local function sensors_refresh()
    local current_second = os.time()
    if current_second == last_sensors_refresh_second then
        return
    end
    last_sensors_refresh_second = current_second

    sensors.tctl = ''
    sensors.junction = ''
    sensors.fan2 = ''
    sensors.fan1 = ''
    sensors.ppt = ''
    sensors.in0 = ''
    sensors.vddgfx = ''
    sensors.composite = ''
    sensors.cpu_temperature = nil
    sensors.gpu_temperature = nil

    local sensors_output = popen('LC_ALL=C.UTF-8 ' .. SENSORS_BIN .. ' 2>/dev/null')
    if sensors_output == '' then
        return
    end

    local fan1_count = 0
    local remaining = 8

    for line in sensors_output:gmatch('[^\r\n]+') do
        local label, value, unit = line:match('^([^:%s]+):?%s+(%S+)%s*(%S*)')
        if label and value then
            local value_with_unit = value
            if unit ~= '' then
                value_with_unit = value .. ' ' .. unit
            end

            if label == 'Tctl' then
                sensors.tctl = value
                sensors.cpu_temperature = tonumber(value:match('[+-]?%d+%.?%d*'))
                remaining = remaining - 1
            elseif label == 'junction' then
                sensors.junction = value
                sensors.gpu_temperature = tonumber(value:match('[+-]?%d+%.?%d*'))
                remaining = remaining - 1
            elseif label == 'fan2' then
                sensors.fan2 = value_with_unit
                remaining = remaining - 1
            elseif label == 'fan1' then
                fan1_count = fan1_count + 1
                if fan1_count == 2 then
                    sensors.fan1 = value_with_unit
                    remaining = remaining - 1
                end
            elseif label == 'PPT' then
                sensors.ppt = value_with_unit
                remaining = remaining - 1
            elseif label == 'in0' and sensors.in0 == '' then
                sensors.in0 = value_with_unit
                remaining = remaining - 1
            elseif label == 'vddgfx' then
                sensors.vddgfx = value_with_unit
                remaining = remaining - 1
            elseif label == 'Composite' then
                sensors.composite = value
                remaining = remaining - 1
            end

            if remaining <= 0 then
                break
            end
        end
    end
end

function conky_sensors_graph_cpu()
    return sensors.cpu_temperature or 0
end

function conky_sensors_graph_gpu()
    return sensors.gpu_temperature or 0
end

local amdgpu = {
    core_ghz = '0.00',
    gpu_percent = '0',
    vram_ghz = '0.00',
    vram_usage_gib = '0.00',
    vram_percent = '0',
    gpu_bar = 0,
    vram_bar = 0,
}

local gpu_top = {
    process_names = {},
    gpu_percents = {},
}

local vram_top = {
    process_names = {},
    vram_usages = {},
}

local TOP_PROCESS_COUNT = 3
local TOP_PROCESS_NAME_WIDTH = 15

-- fdinfo can briefly read 0% while the chip is busy — keep the last GPU ranking
local GPU_TOP_CHIP_IDLE_PERCENT_MAX = 40
local GPU_TOP_LEADING_PROCESS_PERCENT_MIN = 5

local function pad_process_name(process_name)
    if not process_name or process_name == '' then
        return ''
    end
    if #process_name > TOP_PROCESS_NAME_WIDTH then
        return process_name:sub(1, TOP_PROCESS_NAME_WIDTH)
    end
    return process_name .. string.rep(' ', TOP_PROCESS_NAME_WIDTH - #process_name)
end

local function format_vram_usage(vram_usage_mib)
    vram_usage_mib = tonumber(vram_usage_mib) or 0
    if vram_usage_mib >= 1024 then
        return string.format('%.2fGiB', vram_usage_mib / 1024)
    end
    return string.format('%dMiB', math.floor(vram_usage_mib + 0.5))
end

local function insert_top_process(top_processes, process, sort_key, count)
    local sort_value = process[sort_key]
    local process_count = #top_processes

    if process_count == count and sort_value <= top_processes[process_count][sort_key] then
        return
    end

    local insert_at = process_count + 1
    for index = 1, process_count do
        if sort_value > top_processes[index][sort_key] then
            insert_at = index
            break
        end
    end

    table.insert(top_processes, insert_at, process)
    if #top_processes > count then
        top_processes[#top_processes] = nil
    end
end

local function amdgpu_refresh()
    amdgpu.core_ghz = '0.00'
    amdgpu.gpu_percent = '0'
    amdgpu.vram_ghz = '0.00'
    amdgpu.vram_usage_gib = '0.00'
    amdgpu.vram_percent = '0'
    amdgpu.gpu_bar = 0
    amdgpu.vram_bar = 0

    local amdgpu_top_output = fopen(AMDGPU_TOP_PATH)
    if not amdgpu_top_output then
        return
    end

    local is_stats_line = true
    local chip_gpu_percent = 0
    local top_gpu_processes = {}
    local top_vram_processes = {}

    for line in amdgpu_top_output:gmatch('[^\r\n]+') do
        if is_stats_line then
            is_stats_line = false

            local gpu_percent, vram_usage_mib, vram_total_mib, core_clock_mhz, vram_clock_mhz =
                line:match('^([%d%.]+)%s+([%d%.]+)%s+([%d%.]+)%s+([%d%.]+)%s+([%d%.]+)')

            gpu_percent = tonumber(gpu_percent)
            vram_usage_mib = tonumber(vram_usage_mib)
            vram_total_mib = tonumber(vram_total_mib)
            core_clock_mhz = tonumber(core_clock_mhz)
            vram_clock_mhz = tonumber(vram_clock_mhz)

            if gpu_percent == nil
                or vram_usage_mib == nil
                or vram_total_mib == nil
                or core_clock_mhz == nil
                or vram_clock_mhz == nil then
                return
            end

            chip_gpu_percent = gpu_percent
            amdgpu.gpu_percent = string.format('%.0f', gpu_percent)
            amdgpu.gpu_bar = math.min(100, math.max(0, math.floor(gpu_percent + 0.5)))
            amdgpu.vram_usage_gib = string.format('%.2f', vram_usage_mib / 1024)
            amdgpu.core_ghz = string.format('%.2f', core_clock_mhz / 1000)
            amdgpu.vram_ghz = string.format('%.2f', vram_clock_mhz / 1000)

            if vram_total_mib > 0 then
                local vram_percent = (vram_usage_mib / vram_total_mib) * 100
                amdgpu.vram_percent = string.format('%.0f', vram_percent)
                amdgpu.vram_bar = math.min(100, math.max(0, math.floor(vram_percent + 0.5)))
            end
        else
            local process_name, process_gpu_percent, process_vram_usage_mib =
                line:match('^([^\t]+)\t([%d%.]+)\t([%d%.]+)$')

            process_gpu_percent = tonumber(process_gpu_percent)
            process_vram_usage_mib = tonumber(process_vram_usage_mib)

            if process_name
                and process_gpu_percent ~= nil
                and process_vram_usage_mib ~= nil then
                local process = {
                    process_name = process_name,
                    gpu_percent = process_gpu_percent,
                    vram_usage_mib = process_vram_usage_mib,
                }
                insert_top_process(top_gpu_processes, process, 'gpu_percent', TOP_PROCESS_COUNT)
                insert_top_process(top_vram_processes, process, 'vram_usage_mib', TOP_PROCESS_COUNT)
            end
        end
    end

    vram_top.process_names = {}
    vram_top.vram_usages = {}
    for index = 1, #top_vram_processes do
        local process = top_vram_processes[index]
        vram_top.process_names[index] = pad_process_name(process.process_name)
        vram_top.vram_usages[index] = format_vram_usage(process.vram_usage_mib)
    end

    local leading_gpu_percent = 0
    if top_gpu_processes[1] then
        leading_gpu_percent = top_gpu_processes[1].gpu_percent
    end

    if #top_gpu_processes > 0
        and (
            chip_gpu_percent < GPU_TOP_CHIP_IDLE_PERCENT_MAX
            or leading_gpu_percent >= GPU_TOP_LEADING_PROCESS_PERCENT_MIN
        ) then
        gpu_top.process_names = {}
        gpu_top.gpu_percents = {}
        for index = 1, #top_gpu_processes do
            local process = top_gpu_processes[index]
            gpu_top.process_names[index] = pad_process_name(process.process_name)
            gpu_top.gpu_percents[index] = string.format('%6.2f%%', process.gpu_percent)
        end
    end
end

function conky_gpu_top_name(index)
    return indexed(gpu_top.process_names, index)
end

function conky_gpu_top_percent(index)
    return indexed(gpu_top.gpu_percents, index)
end

function conky_vram_top_name(index)
    return indexed(vram_top.process_names, index)
end

function conky_vram_top_usage(index)
    return indexed(vram_top.vram_usages, index)
end

local network = {
    ipv4s = {},
    ipv4_count = '0',
    ula6 = '',
    global_ipv6 = '',
    gateway1 = '',
    gateway2 = '',
    default_route_count = '0',
    dns = {},
    dns_count = '0',
}

local function ipv6_is_ula(ip)
    ip = trim((ip or '')):lower()
    local hextet = ip:match('^([0-9a-f]+):')
    if not hextet then
        return false
    end
    local value = tonumber(hextet, 16)
    return value ~= nil and value >= 0xfc00 and value <= 0xfdff -- fc00::/7
end

local function network_refresh()
    network.ipv4s = {}
    network.ipv4_count = '0'
    network.ula6 = ''
    network.global_ipv6 = ''
    network.gateway1 = ''
    network.gateway2 = ''
    network.default_route_count = '0'
    network.dns = {}
    network.dns_count = '0'

    local ipv4s = popen('LC_ALL=C ip -o -4 addr 2>/dev/null')
    local ipv6s = popen('LC_ALL=C ip -o -6 addr 2>/dev/null')
    local route = popen('LC_ALL=C ip route 2>/dev/null')

    local seen_ipv4 = {}
    for line in ipv4s:gmatch('[^\r\n]+') do
        local iface, ipv4 = line:match('^%d+:%s+(%S+)%s+inet%s+([%d%.]+)/')
        if iface and ipv4 and iface ~= 'lo' and not seen_ipv4[ipv4] then
            seen_ipv4[ipv4] = true
            network.ipv4s[#network.ipv4s + 1] = ipv4
        end
    end
    network.ipv4_count = tostring(#network.ipv4s)

    for line in ipv6s:gmatch('[^\r\n]+') do
        local has_mngtmpaddr = line:find('mngtmpaddr', 1, true) ~= nil
        local has_global_scope = line:find('scope%s+global') ~= nil

        if has_mngtmpaddr and has_global_scope then
            local ipv6 = line:match('inet6%s+([^%s]+)/')
            if ipv6 then
                if ipv6_is_ula(ipv6) then
                    if network.ula6 == '' then
                        network.ula6 = ipv6
                    end
                elseif network.global_ipv6 == ''
                    and line:find('deprecated', 1, true) == nil then
                    network.global_ipv6 = ipv6
                end
            end
        end
    end

    local gateways = {}
    for line in route:gmatch('[^\r\n]+') do
        local gateway = line:match('^default%s+via%s+(%S+)')
        if gateway then
            gateways[#gateways + 1] = gateway
        end
    end
    network.default_route_count = tostring(#gateways)
    network.gateway1 = gateways[1] or ''
    network.gateway2 = gateways[2] or ''

    local resolv = fopen(RESOLV_PATH) or ''
    local nameservers = {}
    for line in resolv:gmatch('[^\r\n]+') do
        local trimmed_line = trim(line)
        if trimmed_line ~= ''
            and not trimmed_line:match('^#')
            and not trimmed_line:match('^;') then
            local nameserver = trimmed_line:match('^nameserver%s+(%S+)')
            if nameserver then
                nameservers[#nameservers + 1] = nameserver
            end
        end
    end
    network.dns = nameservers
    network.dns_count = tostring(#nameservers)
end

function conky_network_ipv4(index)
    return indexed(network.ipv4s, index)
end

function conky_network_dns(index)
    return indexed(network.dns, index)
end

function conky_helper_refresh()
    sensors_refresh()
    amdgpu_refresh()

    local current_time = os.time()
    if last_periodic_refresh > 0
        and (current_time - last_periodic_refresh) < REFRESH_IN_SECONDS then
        return
    end

    last_periodic_refresh = current_time
    version_refresh()
    network_refresh()
end

conky_os_pretty_name = reader(version, 'os_pretty_name')
conky_snapshot_version = reader(version, 'snapshot_version')
conky_is_latest_snapshot_version = reader(version, 'is_latest_snapshot_version')

conky_sensors_tctl = reader(sensors, 'tctl')
conky_sensors_junction = reader(sensors, 'junction')
conky_sensors_fan1 = reader(sensors, 'fan1')
conky_sensors_fan2 = reader(sensors, 'fan2')
conky_sensors_ppt = reader(sensors, 'ppt')
conky_sensors_in0 = reader(sensors, 'in0')
conky_sensors_vddgfx = reader(sensors, 'vddgfx')
conky_sensors_composite = reader(sensors, 'composite')

conky_radeon_core_ghz = reader(amdgpu, 'core_ghz')
conky_radeon_gpu_percent = reader(amdgpu, 'gpu_percent')
conky_radeon_gpu_bar = reader(amdgpu, 'gpu_bar')
conky_radeon_vram_ghz = reader(amdgpu, 'vram_ghz')
conky_radeon_vram_usage_gib = reader(amdgpu, 'vram_usage_gib')
conky_radeon_vram_percent = reader(amdgpu, 'vram_percent')
conky_radeon_vram_bar = reader(amdgpu, 'vram_bar')

conky_network_ula6 = reader(network, 'ula6')
conky_network_ipv4_count = reader(network, 'ipv4_count')
conky_network_global_ipv6 = reader(network, 'global_ipv6')
conky_network_gateway1 = reader(network, 'gateway1')
conky_network_gateway2 = reader(network, 'gateway2')
conky_network_default_route_count = reader(network, 'default_route_count')
conky_network_dns_count = reader(network, 'dns_count')
