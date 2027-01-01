//
//  CircularBuffer.swift
//  KSPlayer
//
//  Created by kintan on 2018/3/9.
//

import Foundation

/// 这个是单生产者，多消费者的阻塞队列和单生产者，多消费者的阻塞环形队列。并且环形队列还要有排序的能力。
/// 因为seek需要清空队列，所以导致他是多消费者。后续可以看下能不能改成单消费者的。
public class CircularBuffer<Item: ObjectQueueItem> {
    private var _buffer = ContiguousArray<Item?>()
//    private let semaphore = DispatchSemaphore(value: 0)
    private let condition = NSCondition()
    private var headIndex = UInt(0)
    private var tailIndex = UInt(0)
    private let expanding: Bool
    private let sorted: Bool
    private var destroyed = false
    private var waitingProducers = 0
    private var waitingConsumers = 0
    private var _totalBytes: Int64 = 0
    public var totalBytes: Int64 {
        condition.lock()
        defer { condition.unlock() }
        return _totalBytes
    }
    private var flushGeneration: UInt64 = 0
    @inline(__always)
    private var _count: Int { Int(tailIndex &- headIndex) }
    @inline(__always)
    public var count: Int {
        condition.lock()
        defer { condition.unlock() }
        return Int(tailIndex &- headIndex)
    }

    public internal(set) var fps: Float = 24
    public private(set) var maxCount: Int
    private var mask: UInt
    public init(initialCapacity: Int = 256, sorted: Bool = false, expanding: Bool = true) {
        self.expanding = expanding
        self.sorted = sorted
        let capacity = initialCapacity.nextPowerOf2()
        _buffer = ContiguousArray<Item?>(repeating: nil, count: Int(capacity))
        maxCount = Int(capacity)
        mask = UInt(maxCount - 1)
        assert(_buffer.count == capacity)
    }

    public func push(_ value: Item) {
        condition.lock()
        defer { condition.unlock() }
        let generation = flushGeneration
        while !destroyed, !expanding, _count == maxCount {
            waitingProducers += 1
            condition.wait()
            waitingProducers -= 1
        }
        // A flush while this producer was waiting for capacity invalidates the
        // value it held: everything queued before the flush is stale.
        if destroyed || generation != flushGeneration {
            return
        }
        if _buffer[Int(tailIndex & mask)] != nil {
            assertionFailure("value is not nil of headIndex: \(headIndex),tailIndex: \(tailIndex), bufferCount: \(_buffer.count), mask: \(mask)")
        }
        _buffer[Int(tailIndex & mask)] = value
        _totalBytes += Int64(max(0, value.size))
        if sorted {
            // 不用sort进行排序，这个比较高效
            var index = tailIndex
            while index > headIndex {
                guard let item = _buffer[Int((index - 1) & mask)] else {
                    assertionFailure("value is nil of index: \((index - 1) & mask) headIndex: \(headIndex),tailIndex: \(tailIndex), bufferCount: \(_buffer.count),  mask: \(mask)")
                    break
                }
                if item.timestamp <= _buffer[Int(index & mask)]!.timestamp {
                    break
                }
                _buffer.swapAt(Int((index - 1) & mask), Int(index & mask))
                index -= 1
            }
        }
        tailIndex &+= 1
        if _count >= maxCount {
            if expanding {
                // No more room left for another append so grow the buffer now.
                _doubleCapacity()
            }
        }
        if waitingConsumers > 0 { condition.broadcast() }
    }

    public func pop(wait: Bool = false, where predicate: ((Item, Int) -> Bool)? = nil) -> Item? {
        condition.lock()
        defer { condition.unlock() }
        if destroyed {
            return nil
        }
        if wait, !destroyed, headIndex == tailIndex {
            waitingConsumers += 1
            condition.wait()
            waitingConsumers -= 1
        }
        if destroyed || headIndex == tailIndex {
            return nil
        }
        let index = Int(headIndex & mask)
        guard let item = _buffer[index] else {
            assertionFailure("value is nil of index: \(index) headIndex: \(headIndex),tailIndex: \(tailIndex), bufferCount: \(_buffer.count), mask: \(mask)")
            return nil
        }
        if let predicate, !predicate(item, _count) {
            return nil
        } else {
            headIndex &+= 1
            _buffer[index] = nil
            _totalBytes -= Int64(max(0, item.size))
            if waitingProducers > 0 { condition.broadcast() }
            return item
        }
    }

    public func search(where predicate: (Item) -> Bool) -> [Item] {
        condition.lock()
        defer { condition.unlock() }
        var i = headIndex
        var result = [Item]()
        while i < tailIndex {
            if let item = _buffer[Int(i & mask)] {
                if predicate(item) {
                    result.append(item)
                    // Free every slot the head advances over, not only the match.
                    //
                    // Skipped items end up *behind* `headIndex`, so nothing reads
                    // them again — but leaving them non-nil permanently occupies
                    // their ring slot. After `initialCapacity` such leaks
                    // `tailIndex` wraps onto a still-occupied slot and `push`
                    // trips its "value is not nil" assertion.
                    //
                    // Reachable from ordinary playback: `FFmpegAssetTrack.search(for:)`
                    // matches only the subtitle cues due at the polled instant, so
                    // every cue stepped over leaks a slot. On a film with embedded
                    // subtitles the 255-slot queue fills within 10-15 minutes and
                    // the app traps on KSPlayer_MEPlayerItem_read.
                    while headIndex <= i {
                        let slot = Int(headIndex & mask)
                        if let removed = _buffer[slot] {
                            _totalBytes -= Int64(max(0, removed.size))
                            _buffer[slot] = nil
                        }
                        headIndex &+= 1
                    }
                }
            } else {
                assertionFailure("value is nil of index: \(i) headIndex: \(headIndex), tailIndex: \(tailIndex), bufferCount: \(_buffer.count), mask: \(mask)")
                return result
            }
            i += 1
        }
        return result
    }

    /// Reads the oldest queued element without removing it.
    public func peekFirst() -> Item? {
        condition.lock()
        defer { condition.unlock() }
        guard !destroyed, headIndex < tailIndex else { return nil }
        return _buffer[Int(headIndex & mask)]
    }

    /// Reads the newest queued element without removing it.
    public func peekLast() -> Item? {
        condition.lock()
        defer { condition.unlock() }
        guard !destroyed, headIndex < tailIndex else { return nil }
        return _buffer[Int((tailIndex &- 1) & mask)]
    }

    /// Reports whether any queued element satisfies `predicate`.
    public func contains(where predicate: (Item) -> Bool) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !destroyed else { return false }
        var i = headIndex
        while i < tailIndex {
            if let item = _buffer[Int(i & mask)], predicate(item) {
                return true
            }
            i += 1
        }
        return false
    }

    /// Drops leading elements that satisfy `shouldDrop` and keeps the tail intact.
    public func dropPrefix(while shouldDrop: (Item) -> Bool) {
        condition.lock()
        defer { condition.unlock() }
        guard !destroyed else { return }
        var dropped = false
        while headIndex < tailIndex {
            let index = Int(headIndex & mask)
            guard let item = _buffer[index], shouldDrop(item) else { break }
            _buffer[index] = nil
            _totalBytes -= Int64(max(0, item.size))
            headIndex &+= 1
            dropped = true
        }
        if dropped, waitingProducers > 0 { condition.broadcast() }
    }

    /// Advances the head to the last element satisfying `anchor`, clearing only
    /// the skipped slots before it and leaving `[anchorIndex, tailIndex)` intact.
    public func dropPrefixKeepingFromLast(where anchor: (Item) -> Bool) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !destroyed, headIndex < tailIndex else { return false }
        var anchorIndex: UInt?
        var i = headIndex
        while i < tailIndex {
            if let item = _buffer[Int(i & mask)], anchor(item) {
                anchorIndex = i
            }
            i += 1
        }
        guard let anchorIndex else { return false }
        while headIndex < anchorIndex {
            let slot = Int(headIndex & mask)
            if let removed = _buffer[slot] {
                _totalBytes -= Int64(max(0, removed.size))
                _buffer[slot] = nil
            }
            headIndex &+= 1
        }
        if waitingProducers > 0 { condition.broadcast() }
        return true
    }

    public func truncateTail(fromFirstWhere predicate: (Item) -> Bool) -> Item? {
        condition.lock()
        defer { condition.unlock() }
        var index = headIndex
        var cutIndex: UInt?
        var retained: Item?
        while index < tailIndex {
            if let item = _buffer[Int(index & mask)], predicate(item) {
                cutIndex = index
                retained = item
                break
            }
            index &+= 1
        }
        guard let cutIndex, let retained else { return nil }
        index = cutIndex
        while index < tailIndex {
            let slot = Int(index & mask)
            if let removed = _buffer[slot] {
                _totalBytes -= Int64(max(0, removed.size))
                _buffer[slot] = nil
            }
            index &+= 1
        }
        tailIndex = cutIndex
        if waitingProducers > 0 { condition.broadcast() }
        return retained
    }

    public func truncateTail(fromLastWhere predicate: (Item) -> Bool) -> Item? {
        condition.lock()
        defer { condition.unlock() }
        var index = headIndex
        var cutIndex: UInt?
        var retained: Item?
        while index < tailIndex {
            if let item = _buffer[Int(index & mask)], predicate(item) {
                cutIndex = index
                retained = item
            }
            index &+= 1
        }
        guard let cutIndex, let retained else { return nil }
        index = cutIndex
        while index < tailIndex {
            let slot = Int(index & mask)
            if let removed = _buffer[slot] {
                _totalBytes -= Int64(max(0, removed.size))
                _buffer[slot] = nil
            }
            index &+= 1
        }
        tailIndex = cutIndex
        if waitingProducers > 0 { condition.broadcast() }
        return retained
    }

    public func flush() {
        condition.lock()
        defer { condition.unlock() }
        flushGeneration &+= 1
        headIndex = 0
        tailIndex = 0
        _totalBytes = 0
        _buffer.removeAll(keepingCapacity: !destroyed)
        _buffer.append(contentsOf: ContiguousArray<Item?>(repeating: nil, count: destroyed ? 1 : maxCount))
        if waitingProducers > 0 || waitingConsumers > 0 { condition.broadcast() }
    }

    func wake() {
        condition.lock()
        condition.broadcast()
        condition.unlock()
    }

    public func shutdown() {
        condition.lock()
        defer { condition.unlock() }
        destroyed = true
        headIndex = 0
        tailIndex = 0
        _totalBytes = 0
        _buffer.removeAll()
        condition.broadcast()
    }

    private func _doubleCapacity() {
        var newBacking: ContiguousArray<Item?> = []
        let newCapacity = maxCount << 1 // Double the storage.
        precondition(newCapacity > 0, "Can't double capacity of \(_buffer.count)")
        assert(newCapacity % 2 == 0)
        newBacking.reserveCapacity(newCapacity)
        let head = Int(headIndex & mask)
        newBacking.append(contentsOf: _buffer[head ..< maxCount])
        if head > 0 {
            newBacking.append(contentsOf: _buffer[0 ..< head])
        }
        let repeatitionCount = newCapacity &- newBacking.count
        newBacking.append(contentsOf: repeatElement(nil, count: repeatitionCount))
        headIndex = 0
        tailIndex = UInt(newBacking.count &- repeatitionCount)
        _buffer = newBacking
        maxCount = newCapacity
        mask = UInt(maxCount - 1)
    }
}

extension FixedWidthInteger {
    /// Returns the next power of two.
    @inline(__always)
    func nextPowerOf2() -> Self {
        guard self != 0 else {
            return 1
        }
        return 1 << (Self.bitWidth - (self - 1).leadingZeroBitCount)
    }
}
