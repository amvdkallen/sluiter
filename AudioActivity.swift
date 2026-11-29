import CoreAudio
import Darwin

// Private maar stabiele libsystem-functie: welk proces is "verantwoordelijk" voor een ander.
// Nodig omdat geluid vaak uit een hulpproces komt (Safari → com.apple.WebKit.GPU,
// Chrome → Chrome Helper) dat niet als kind onder de app hangt.
@_silgen_name("responsibility_get_pid_responsible_for_pid")
private func responsibility_get_pid_responsible_for_pid(_ pid: pid_t) -> pid_t

/// Welke processen nu geluid afspelen, via CoreAudio (macOS 14.2+, geen toestemming nodig).
enum AudioActivity {
    /// Pid's die op dit moment audio uitsturen, plus de app die er verantwoordelijk voor is.
    static func playingPIDs() -> Set<pid_t> {
        guard #available(macOS 14.2, *) else { return [] }
        var out = Set<pid_t>()
        for obj in processObjects() {
            guard boolProperty(obj, kAudioProcessPropertyIsRunningOutput) else { continue }
            var pid: pid_t = -1
            var size = UInt32(MemoryLayout<pid_t>.size)
            var addr = address(kAudioProcessPropertyPID)
            guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &pid) == noErr, pid > 0 else { continue }
            out.insert(pid)
            let responsible = responsibility_get_pid_responsible_for_pid(pid)
            if responsible > 0 { out.insert(responsible) }
        }
        return out
    }

    @available(macOS 14.2, *)
    private static func processObjects() -> [AudioObjectID] {
        var addr = address(kAudioHardwarePropertyProcessObjectList)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func boolProperty(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
        var addr = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value) == noErr && value != 0
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }
}
