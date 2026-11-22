import Foundation
import CoreMIDI

/// Publishes a CoreMIDI virtual source that Ableton Live sees as a MIDI input port.
/// In Live: Preferences → Link/Tempo/MIDI → enable "Track" for `Multisampler Out`,
/// then set the instrument track's "MIDI From" to it.
final class MIDIEngine: @unchecked Sendable {

    static let portName = "Multisampler Out"

    private var client = MIDIClientRef()
    private var source = MIDIEndpointRef()
    private(set) var isReady = false

    init() {
        var status = MIDIClientCreateWithBlock("Multisampler" as CFString, &client, nil)
        guard status == noErr else {
            NSLog("MIDIClientCreate failed: \(status)")
            return
        }
        status = MIDISourceCreateWithProtocol(client, Self.portName as CFString, ._1_0, &source)
        guard status == noErr else {
            NSLog("MIDISourceCreate failed: \(status)")
            return
        }
        // Make the endpoint sticky across relaunches so Live remembers the enabled port.
        MIDIObjectSetIntegerProperty(source, kMIDIPropertyUniqueID, 0x4D53_0001)
        isReady = true
    }

    deinit {
        if source != 0 { MIDIEndpointDispose(source) }
        if client != 0 { MIDIClientDispose(client) }
    }

    // MARK: - Sending

    func noteOn(_ note: UInt8, velocity: UInt8, channel: UInt8) {
        send(status: 0x90 | (channel & 0x0F), note, velocity)
    }

    func noteOff(_ note: UInt8, channel: UInt8) {
        send(status: 0x80 | (channel & 0x0F), note, 0)
    }

    /// All Notes Off + All Sound Off on every channel. Used on stop/panic.
    func panic() {
        for ch in UInt8(0)..<16 {
            send(status: 0xB0 | ch, 120, 0)  // All Sound Off
            send(status: 0xB0 | ch, 123, 0)  // All Notes Off
            send(status: 0xB0 | ch, 64, 0)   // Sustain pedal up
        }
    }

    /// Sends one MIDI 1.0 channel-voice message.
    ///
    /// The endpoint is created with `MIDISourceCreateWithProtocol`, so it speaks
    /// Universal MIDI Packets and must be fed via `MIDIReceivedEventList`. The old code
    /// pushed raw 1.0 bytes through the legacy `MIDIReceived`/`MIDIPacketList` path —
    /// mixing the two APIs. CoreMIDI still delivered traffic (Live's MIDI indicator
    /// blinked) but it never decoded as a note, so nothing ever sounded.
    private func send(status: UInt8, _ data1: UInt8, _ data2: UInt8) {
        guard isReady else { return }

        // UMP message type 0x2 = MIDI 1.0 Channel Voice, group 0, in a single 32-bit word:
        // [ 0x2 | group | status+channel | data1 | data2 ]
        let word: UInt32 = 0x2000_0000
            | (UInt32(status) << 16)
            | (UInt32(data1 & 0x7F) << 8)
            | UInt32(data2 & 0x7F)

        var list = MIDIEventList()
        var packet = MIDIEventListInit(&list, ._1_0)
        packet = withUnsafePointer(to: word) {
            MIDIEventListAdd(&list, MemoryLayout<MIDIEventList>.size, packet, 0, 1, $0)
        }
        guard packet != nil else { return }
        MIDIReceivedEventList(source, &list)
    }
}
