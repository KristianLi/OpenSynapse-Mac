import Observation
import RazerCore
import SwiftUI

/// Busy flag, status line and error banner shared by every device page.
@MainActor
@Observable
class PageModel {
    var busy = false
    var loaded = false
    var status: String?
    var error: String?

    func run(_ label: String, _ body: () async throws -> String?) async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            status = try await body() ?? L("\(label)已应用", "\(label) applied")
        } catch {
            self.error = L("\(label)失败：\(error.localizedDescription)", "\(label) failed: \(error.localizedDescription)")
            status = nil
        }
    }
}

extension RazerColor {
    var color: Color { Color(.sRGB, red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255) }

    init(_ color: Color) {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .black
        self.init(UInt8((ns.redComponent * 255).rounded().clamped(0, 255)),
                  UInt8((ns.greenComponent * 255).rounded().clamped(0, 255)),
                  UInt8((ns.blueComponent * 255).rounded().clamped(0, 255)))
    }
}

extension Double {
    func clamped(_ low: Double, _ high: Double) -> Double { Swift.min(Swift.max(self, low), high) }
}

// MARK: OpenRazer

@MainActor
@Observable
final class OpenRazerModel: PageModel {
    let device: OpenRazerDevice
    var state = OpenRazerState()

    var dpiX = 800.0
    var dpiY = 800.0
    var dpiLinked = true
    var pollingRate = 1000
    var stages: [DpiStage] = []
    var activeStage: UInt8 = 1
    var idleMinutes = 5.0
    var lowBattery = 10
    var brightness: [LedZone: Double] = [:]
    var lightingZone: LedZone = .all
    var lighting: [LedZone: LightingSettings] = [:]
    var matrixColor = RazerColor.razerGreen
    var scrollMode: ScrollMode = .tactile
    var scrollAcceleration = false
    var smartReel = false
    var keyswitch: KeyswitchOptimization = .gaming
    var hyperPollingMode = 1
    var mappingButtons: [UInt8] = []
    var mappingLayer: MappingLayer = .normal
    var assignments: [MappingLayer: [UInt8: ButtonAssignment]] = [:]
    /// Assignments as first read in this session, so a change can be undone.
    var originalAssignments: [MappingLayer: [UInt8: ButtonAssignment]] = [:]
    var mappingLoaded = false

    init(device: OpenRazerDevice) {
        self.device = device
        super.init()
        let zones = device.lightingZones.values.filter { !$0.effects.isEmpty }.map(\.zone).sorted()
        lightingZone = zones.contains(device.definition.defaultLedZone) ? device.definition.defaultLedZone : zones.first ?? .all
        for zone in zones {
            let effects = device.lightingZones[zone]!.orderedEffects
            let initial = effects.first { $0 == .static } ?? effects.first { $0 != .off } ?? .off
            lighting[zone] = LightingSettings(effect: initial)
        }
    }

    /// A write whose paired read the firmware refused (0x05/0x03) almost always fails the
    /// same way, so it is hidden along with the read.
    private static let pairedReads: [Capability: Capability] = [
        .scrollModeWrite: .scrollModeRead, .scrollAccelerationWrite: .scrollAccelerationRead,
        .smartReelWrite: .smartReelRead, .keyswitchOptimizationWrite: .keyswitchOptimizationRead,
        .idleTimeoutWrite: .idleTimeoutRead, .lowBatteryThresholdWrite: .lowBatteryThresholdRead,
        .dpiStagesWrite: .dpiStagesRead, .pollingRateWrite: .pollingRateRead, .dpiWrite: .dpiRead,
    ]

    func has(_ capability: Capability) -> Bool {
        guard device.has(capability), !state.unsupported.contains(capability) else { return false }
        if let read = Self.pairedReads[capability], state.unsupported.contains(read) { return false }
        return true
    }

    /// Zones whose brightness read the device rejected (e.g. the matrix-wide zone 0x00 on
    /// mice that only light the logo and wheel) are not offered.
    private func zoneResponds(_ caps: LightingZoneCapabilities) -> Bool {
        !loaded || !caps.canReadBrightness || state.brightness[caps.zone] != nil
    }

    var effectZones: [LightingZoneCapabilities] {
        let zones = device.lightingZones.values.filter { !$0.effects.isEmpty }.sorted { $0.zone < $1.zone }
        let responding = zones.filter(zoneResponds)
        return responding.isEmpty ? zones : responding
    }

    var brightnessZones: [LightingZoneCapabilities] {
        device.lightingZones.values.filter { $0.canWriteBrightness && zoneResponds($0) }.sorted { $0.zone < $1.zone }
    }

    func load() async {
        busy = true
        defer { busy = false }
        if !loaded, device.has(.deviceModeWrite) {
            _ = try? await device.ensureDriverMode()
        }
        state = await device.readState()
        loaded = true
        if let dpi = state.dpi {
            dpiX = Double(dpi.x)
            dpiY = Double(dpi.y)
            dpiLinked = dpi.x == dpi.y
        }
        if let rate = state.pollingRate { pollingRate = rate }
        if let value = state.dpiStages {
            stages = value.stages
            activeStage = value.activeStage
        }
        if let idle = state.idleSeconds { idleMinutes = Double(idle) / 60 }
        if let threshold = state.lowBatteryThreshold { lowBattery = min(max((threshold + 2) / 5 * 5, 5), 25) }
        for (zone, value) in state.brightness { brightness[zone] = Double(value) }
        for zone in brightnessZones.map(\.zone) where brightness[zone] == nil { brightness[zone] = 255 }
        if let mode = state.scrollMode { scrollMode = mode }
        if let value = state.scrollAcceleration { scrollAcceleration = value }
        if let value = state.smartReel { smartReel = value }
        if let value = state.keyswitch { keyswitch = value }
        if !effectZones.contains(where: { $0.zone == lightingZone }), let first = effectZones.first {
            lightingZone = first.zone
        }
        error = state.errors.isEmpty ? nil : state.errors.joined(separator: "\n")
        status = L("已读取设备状态", "Device state read")
        await loadMappings()
    }

    func loadMappings() async {
        guard device.mayHaveButtonMapping else { return }
        mappingButtons = (try? await device.mappableButtons()) ?? []
        var read: [MappingLayer: [UInt8: ButtonAssignment]] = [:]
        for layer in MappingLayer.allCases {
            for button in mappingButtons {
                if let value = try? await device.buttonAssignment(button, layer: layer) {
                    read[layer, default: [:]][button] = value
                }
            }
        }
        assignments = read
        if !mappingLoaded { originalAssignments = read }
        mappingLoaded = true
    }

    func buttonName(_ button: UInt8) -> String {
        MappingActions.buttonName(button, productId: device.definition.productId)
    }

    /// The normal-layer left button stays locked so a mapping can never take away the click.
    func isLocked(_ button: UInt8, layer: MappingLayer) -> Bool { button == 0x01 && layer == .normal }

    func applyMapping(_ button: UInt8, layer: MappingLayer, _ assignment: ButtonAssignment) async {
        await run(L("按键设置", "Button mapping")) {
            try await device.setButtonAssignment(button, layer: layer, assignment)
            assignments[layer, default: [:]][button] = assignment
            return L("\(buttonName(button))（\(layer.displayName)）已设为 \(MappingActions.describe(assignment))", "\(buttonName(button)) (\(layer.displayName)) set to \(MappingActions.describe(assignment))")
        }
    }

    func refreshBattery() async {
        guard !busy else { return }
        if let value = try? await device.readBatteryOnly() {
            state.batteryPercent = value.percent
            state.charging = value.charging ?? state.charging
        }
    }

    /// False once a wireless mouse stops answering through its receiver: switched off, asleep, or
    /// plugged in by cable, which moves it to its wired entry while the receiver stays plugged in.
    /// Only battery devices are checked; a wired-only device leaves the list when unplugged.
    func stillAnswers() async -> Bool {
        guard loaded, !busy, device.has(.batteryRead) else { return true }
        busy = true
        defer { busy = false }
        do {
            let value = try await device.readBatteryOnly()
            state.batteryPercent = value.percent ?? state.batteryPercent
            state.charging = value.charging ?? state.charging
            return true
        } catch RazerError.timeout {
            return false
        } catch {
            return true
        }
    }

    func applyDpi() async {
        let x = Int(dpiX.rounded())
        let y = dpiLinked ? x : Int(dpiY.rounded())
        await run("DPI") {
            if let actual = try await device.setDpi(x: x, y: y) {
                state.dpi = actual
                dpiX = Double(actual.x)
                dpiY = Double(actual.y)
                return actual == (x, y) ? L("DPI 已设为 \(actual.x) × \(actual.y)", "DPI set to \(actual.x) × \(actual.y)") : L("设备当前 DPI 为 \(actual.x) × \(actual.y)（与设置值不同）", "Device DPI is now \(actual.x) × \(actual.y) (differs from the requested value)")
            }
            return nil
        }
    }

    func applyPollingRate(_ hertz: Int) async {
        await run(L("回报率", "Polling rate")) {
            let actual = try await device.setPollingRate(hertz)
            if let actual {
                pollingRate = actual
                state.pollingRate = actual
                return actual == hertz ? L("回报率已设为 \(actual) Hz", "Polling rate set to \(actual) Hz") : L("设备当前回报率为 \(actual) Hz（未接受 \(hertz) Hz）", "Device polling rate is now \(actual) Hz (\(hertz) Hz not accepted)")
            }
            pollingRate = hertz
            return nil
        }
    }

    func applyStages() async {
        let renumbered = stages.enumerated().map { DpiStage(number: UInt8($0.offset + 1), x: $0.element.x, y: $0.element.y) }
        let active = min(max(activeStage, 1), UInt8(renumbered.count))
        await run(L("DPI 档位", "DPI stages")) {
            try await device.setDpiStages(DpiStages(activeStage: active, stages: renumbered))
            stages = renumbered
            activeStage = active
            state.dpiStages = DpiStages(activeStage: active, stages: renumbered)
            return nil
        }
    }

    /// Switches to a saved stage from the menu bar. Writes the table as read from the mouse, not
    /// `stages`, which may hold unsaved edits from the device page.
    func selectStage(_ stage: DpiStage) async {
        guard let saved = state.dpiStages else { return }
        await run(L("DPI 档位", "DPI stages")) {
            let updated = DpiStages(activeStage: stage.number, stages: saved.stages)
            try await device.setDpiStages(updated)
            state.dpiStages = updated
            activeStage = stage.number
            let actual = try await device.setDpi(x: stage.x, y: stage.y) ?? (stage.x, stage.y)
            state.dpi = actual
            dpiX = Double(actual.x)
            dpiY = Double(actual.y)
            dpiLinked = actual.x == actual.y
            return L("DPI 已设为 \(actual.x) × \(actual.y)", "DPI set to \(actual.x) × \(actual.y)")
        }
    }

    func addStage() {
        guard stages.count < 5 else { return }
        let last = stages.last?.x ?? 800
        let value = min(last * 2, device.maximumDpi)
        stages.append(DpiStage(number: UInt8(stages.count + 1), x: value, y: value))
    }

    func removeStage(at index: Int) {
        guard stages.count > 1, stages.indices.contains(index) else { return }
        stages.remove(at: index)
        if Int(activeStage) > stages.count { activeStage = UInt8(stages.count) }
    }

    func applyIdle() async {
        let seconds = Int((idleMinutes * 60).rounded())
        await run(L("休眠时间", "Sleep timer")) {
            try await device.setIdleTime(seconds: min(max(seconds, 60), 900))
            return nil
        }
    }

    func applyLowBattery() async {
        await run(L("低电量提醒", "Low-battery warning")) {
            try await device.setLowBatteryThreshold(percent: lowBattery)
            return nil
        }
    }

    func applyBrightness(_ zone: LedZone) async {
        let value = UInt8((brightness[zone] ?? 255).rounded().clamped(0, 255))
        await run(L("\(zone.displayName)亮度", "\(zone.displayName) brightness")) {
            try await device.setBrightness(value, zone: zone)
            return L("\(zone.displayName)亮度已设为 \(Int(Double(value) / 255 * 100))%", "\(zone.displayName) brightness set to \(Int(Double(value) / 255 * 100))%")
        }
    }

    func brightnessPercent(_ zone: LedZone) -> Int {
        Int(((brightness[zone] ?? 255) / 255 * 100).rounded())
    }

    func applyBrightness(percent: Int, zone: LedZone) async {
        brightness[zone] = (Double(percent) * 2.55).rounded()
        await applyBrightness(zone)
    }

    /// Effects every lit zone can show, for the menu bar. Custom frames need the device page.
    var quickEffects: [LightingEffect] {
        let zones = effectZones
        return (zones.first?.orderedEffects ?? []).filter { effect in
            effect != .custom && zones.allSatisfy { $0.effects.contains(effect) }
        }
    }

    func applyEffectToAllZones(_ effect: LightingEffect) async {
        await run(L("灯效", "Lighting effect")) {
            for caps in effectZones {
                var settings = lighting[caps.zone] ?? LightingSettings(effect: effect)
                settings.effect = effect
                settings.zone = caps.zone
                try await device.setLighting(settings)
                lighting[caps.zone] = settings
            }
            return L("灯效：\(effect.displayName)", "Effect: \(effect.displayName)")
        }
    }

    /// Picks up what the mouse's own buttons changed, right before the menu bar menu shows it.
    func refreshQuick() async {
        guard loaded, !busy else { return }
        await refreshBattery()
        guard device.has(.dpiRead), !state.unsupported.contains(.dpiRead), !busy,
              let dpi = try? await device.getDpi() else { return }
        state.dpi = dpi
        dpiX = Double(dpi.x)
        dpiY = Double(dpi.y)
        dpiLinked = dpi.x == dpi.y
    }

    func applyLighting() async {
        guard var settings = lighting[lightingZone] else { return }
        settings.zone = lightingZone
        await run(L("灯效", "Lighting effect")) {
            try await device.setLighting(settings)
            return L("\(lightingZone.displayName)：\(settings.effect.displayName)", "\(lightingZone.displayName): \(settings.effect.displayName)")
        }
    }

    func applyMatrixColor() async {
        await run(L("整键盘颜色", "Keyboard colour")) {
            try await device.setMatrixColor(matrixColor)
            return nil
        }
    }

    func applyScrollMode() async { await run(L("滚轮模式", "Scroll mode")) { try await device.setScrollMode(scrollMode); return nil } }
    func applyScrollAcceleration() async { await run(L("滚轮加速", "Scroll acceleration")) { try await device.setScrollAcceleration(scrollAcceleration); return nil } }
    func applySmartReel() async { await run(L("智能滚轮", "Smart Reel")) { try await device.setSmartReel(smartReel); return nil } }
    func applyKeyswitch() async { await run(L("按键优化", "Keyswitch optimisation")) { try await device.setKeyswitchOptimization(keyswitch); return nil } }
    func applyHyperPolling() async {
        await run(L("接收器指示灯", "Receiver indicator")) { try await device.setHyperPollingIndicator(mode: UInt8(hyperPollingMode)); return nil }
    }
}

// MARK: Protocol 25 keyboards

@MainActor
@Observable
final class KeyboardModel: PageModel {
    let device: Keyboard25Device
    var state = Keyboard25State()
    var gameMode = false
    var pollingRate = 1000
    let lighting: ChromaModel

    init(device: Keyboard25Device) {
        self.device = device
        lighting = ChromaModel(device: device.lighting, identity: false)
    }

    func load() async {
        busy = true
        defer { busy = false }
        state = await device.readState()
        loaded = true
        if let value = state.gameMode { gameMode = value }
        if let value = state.pollingRate { pollingRate = value }
        error = state.errors.isEmpty ? nil : state.errors.joined(separator: "\n")
        status = L("已读取设备状态", "Device state read")
        await lighting.load()
    }

    func applyGameMode() async { await run(L("游戏模式", "Game mode")) { try await device.setGameMode(gameMode); return nil } }

    func applyPollingRate(_ hertz: Int) async {
        await run(L("回报率", "Polling rate")) {
            try await device.setPollingRate(hertz)
            pollingRate = hertz
            return L("回报率已设为 \(hertz) Hz", "Polling rate set to \(hertz) Hz")
        }
    }
}

// MARK: Chroma lighting

@MainActor
@Observable
final class ChromaModel: PageModel {
    let device: ChromaDevice
    let identity: Bool
    var state = ChromaState()
    var effect: ChromaEffect = .static
    var colors: [RazerColor] = [.razerGreen, RazerColor(0, 0x90, 0xFF)]
    var brightness = 70.0

    init(device: ChromaDevice, identity: Bool = true) {
        self.device = device
        self.identity = identity
    }

    func load() async {
        busy = true
        defer { busy = false }
        state = await device.readState(includeIdentity: identity)
        loaded = true
        if let value = state.effect { effect = value }
        for (index, color) in state.colors.prefix(2).enumerated() { colors[index] = color }
        if let value = state.brightnessPercent { brightness = Double(value) }
        error = state.errors.isEmpty ? nil : state.errors.joined(separator: "\n")
    }

    func applyEffect() async {
        await run(L("灯效", "Lighting effect")) {
            try await device.setEffect(effect, colors: colors)
            return L("灯效：\(effect.displayName)", "Effect: \(effect.displayName)")
        }
    }

    func applyBrightness() async {
        await run(L("亮度", "Brightness")) {
            try await device.setBrightness(percent: Int(brightness.rounded()))
            return L("亮度已设为 \(Int(brightness.rounded()))%", "Brightness set to \(Int(brightness.rounded()))%")
        }
    }
}

// MARK: Audio

@MainActor
@Observable
final class AudioModel: PageModel {
    let device: HeadsetAudioDevice
    let lighting: KrakenModel?
    var state = HeadsetAudioState()
    var preset: UInt8 = 0
    var bands: [Double] = []
    var bass = 0.0
    var micMuted = false
    var micVolume = 50.0
    var source: AudioSource = .usb
    var noiseSuppression = false
    var ancState: AncState = .off
    var ancLevel = 5

    init(device: HeadsetAudioDevice, lighting: KrakenModel?) {
        self.device = device
        self.lighting = lighting
    }

    func load() async {
        busy = true
        defer { busy = false }
        state = await device.readState()
        loaded = true
        if let value = state.eqPreset { preset = value }
        if let value = state.eqBands { bands = value.map(Double.init) }
        if let value = state.bass { bass = Double(value) }
        if let value = state.micMuted { micMuted = value }
        if let value = state.micVolume { micVolume = Double(value) }
        if let value = state.audioSource { source = value }
        if let value = state.noiseSuppression { noiseSuppression = value }
        if let value = state.ancState { ancState = value }
        if let value = state.ancLevel { ancLevel = Int(value) }
        status = state.errors.isEmpty ? L("已读取设备状态", "Device state read") : L("部分项目设备未回答，已隐藏", "Some items got no answer from the device and are hidden")
    }

    func applyPreset() async { await run(L("均衡器预设", "EQ preset")) { try await device.setEqPreset(preset); return nil } }
    func applyBands() async {
        await run(L("均衡器", "Equaliser")) { try await device.setEqBands(bands.map { UInt8($0.rounded().clamped(0, 100)) }); return nil }
    }
    func applyBass() async { await run(L("低音增强", "Bass boost")) { try await device.setBass(UInt8(bass.rounded())); return nil } }
    func applyMicMute() async { await run(L("麦克风静音", "Microphone mute")) { try await device.setMicMute(micMuted); return nil } }
    func applyMicVolume() async { await run(L("麦克风音量", "Microphone volume")) { try await device.setMicVolume(UInt8(micVolume.rounded())); return nil } }
    func applySource() async { await run(L("音源", "Audio source")) { try await device.setAudioSource(source); return nil } }
    func applyNoiseSuppression() async { await run(L("降噪", "Noise suppression")) { try await device.setNoiseSuppression(noiseSuppression); return nil } }
    func applyAnc() async { await run(L("主动降噪", "Active noise cancelling")) { try await device.setAnc(ancState, level: UInt8(ancLevel)); return nil } }
}

// MARK: Kraken

@MainActor
@Observable
final class KrakenModel: PageModel {
    let device: KrakenDevice
    var settings: LightingSettings

    init(device: KrakenDevice) {
        self.device = device
        settings = LightingSettings(effect: device.model.effects.contains(.static) ? .static : device.model.effects[0])
    }

    func apply() async {
        await run(L("灯效", "Lighting effect")) {
            try await device.setLighting(settings)
            return L("灯效：\(settings.effect.displayName)", "Effect: \(settings.effect.displayName)")
        }
    }
}

// MARK: BlackShark

@MainActor
@Observable
final class BlackSharkModel: PageModel {
    let device: BlackSharkDevice
    var state = BlackSharkState()
    var sidetone = 0.0
    var thx = false
    var ancMode: BlackSharkAncMode = .off
    var ancLevel = 2
    var gameChat = 10.0

    let lighting: LampArrayModel?

    init(device: BlackSharkDevice, lighting: LampArrayModel?) {
        self.device = device
        self.lighting = lighting
    }

    func load() async {
        busy = true
        defer { busy = false }
        do {
            state = try await device.readState()
            loaded = true
            if let value = state.sidetone { sidetone = Double(value) }
            if let value = state.thx { thx = value }
            if let value = state.ancMode { ancMode = value }
            if let value = state.ancLevel { ancLevel = min(max(value, 1), 4) }
            if let value = state.gameChat { gameChat = Double(value) }
            error = nil
            status = state.batteryPercent == nil ? L("耳机没有回答，可能处于休眠或未开机；开机后会自动连上", "The headset is not answering; it may be asleep or switched off. It will connect automatically once it is on") : L("已读取设备状态", "Device state read")
        } catch {
            loaded = true
            self.error = L("读取失败：\(error.localizedDescription)", "Read failed: \(error.localizedDescription)")
        }
    }

    func applySidetone() async { await run(L("侧音", "Sidetone")) { try await device.setSidetone(Int(sidetone.rounded())); return nil } }
    func applyThx() async { await run(L("THX 空间音效", "THX Spatial Audio")) { try await device.setThx(thx); return nil } }
    func applyAnc() async { await run(L("降噪模式", "Noise cancelling mode")) { try await device.setAnc(ancMode, level: ancLevel); return nil } }
    func applyGameChat() async { await run(L("游戏/聊天平衡", "Game/chat balance")) { try await device.setGameChat(Int(gameChat.rounded())); return nil } }
}

// MARK: HID LampArray

@MainActor
@Observable
final class LampArrayModel: PageModel {
    let device: LampArrayDevice
    var color = RazerColor.razerGreen
    var brightness = 100.0

    init(device: LampArrayDevice) {
        self.device = device
    }

    private var intensity: UInt8 { UInt8((brightness / 100 * 255).rounded().clamped(0, 255)) }

    func apply() async {
        await run(L("灯光", "Lights")) {
            try await device.setColor(color, brightness: intensity)
            return L("已把 \(device.lampCount) 个灯设为所选颜色", "Set \(device.lampCount) lamps to the chosen colour")
        }
    }

    func off() async {
        await run(L("关灯", "Lights off")) {
            try await device.off()
            return L("灯光已关闭", "Lights turned off")
        }
    }

    func restoreDeviceEffect() async {
        await run(L("恢复设备灯效", "Restore device effect")) {
            try await device.restoreDeviceEffect()
            return L("已交还给设备自带灯效", "Handed back to the device's own effect")
        }
    }
}
