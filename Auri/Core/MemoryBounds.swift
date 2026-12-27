import Darwin
import Foundation

// The two mechanisms that keep live listening from exhausting memory:
// `LatestValueMailbox` bounds every hand-off from the audio threads to the main
// actor, and `MemoryFuse` catches anything the first one can't see, such as a
// leak inside a system framework.

/// Delivers values from any thread to the main actor while holding at most ONE
/// undelivered value: a newer value replaces an unread older one.
///
/// `Task { @MainActor in … }` or `DispatchQueue.main.async` per audio buffer is
/// an unbounded queue. If the main thread is slower than the audio, each queued
/// block retains its payload (~390 KB per spectrogram frame, ~580 KB per
/// analysis window) until the machine runs out of memory.
final class LatestValueMailbox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: Value?
    private var consumerActive = false
    private var replaced: UInt64 = 0

    /// Values dropped because a newer one arrived before they were read.
    var replacedCount: UInt64 { lock.withLock { replaced } }

    func resetReplacedCount() { lock.withLock { replaced = 0 } }

    func post(_ value: Value, consumer: @escaping @MainActor (Value) async -> Void) {
        guard offer(value) else { return }
        Task { @MainActor in
            while let next = self.take() {
                await consumer(next)
            }
        }
    }

    // `offer` and `take` are internal only so the tests can step through every
    // interleaving. Use `post`.

    /// Stores `value`. Returns true when the caller must start a consumer.
    func offer(_ value: Value) -> Bool {
        lock.withLock {
            if pending != nil { replaced &+= 1 }
            pending = value
            let mustStart = !consumerActive
            consumerActive = true
            return mustStart
        }
    }

    /// Takes the pending value. Returning nil also retires the consumer, under
    /// the same lock, so a concurrent `offer` can't be stranded.
    func take() -> Value? {
        lock.withLock {
            guard let value = pending else {
                consumerActive = false
                return nil
            }
            pending = nil
            return value
        }
    }
}

enum MemoryFuse {
    // ponytail: fixed fraction of RAM, make it a setting if it ever trips on a healthy run
    static let limitBytes = ProcessInfo.processInfo.physicalMemory / 4

    static var isBlown: Bool { footprintBytes() > limitBytes }

    /// This process's physical footprint (Activity Monitor's "Memory" column),
    /// or 0 when the kernel won't report it.
    static func footprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
