//
//  CGSSpace.swift
//  Gliese
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at http://mozilla.org/MPL/2.0/.
//
// Original source: https://github.com/avaidyam/Parrot/
// Modified by Alexander on 2024-10-27

import AppKit

public final class CGSSpace {
    private let identifier: CGSSpaceID
    private var isDestroyed = false

    public var windows: Set<NSWindow> = [] {
        didSet {
            guard !isDestroyed else { return }
            let remove = oldValue.subtracting(self.windows)
            let add = self.windows.subtracting(oldValue)
            let connection = _CGSDefaultConnection()

            let removeNumbers = remove.map { $0.windowNumber }.filter { $0 > 0 }
            if !removeNumbers.isEmpty {
                CGSRemoveWindowsFromSpaces(connection, removeNumbers as NSArray, [self.identifier])
            }
            let addNumbers = add.map { $0.windowNumber }.filter { $0 > 0 }
            if !addNumbers.isEmpty {
                CGSAddWindowsToSpaces(connection, addNumbers as NSArray, [self.identifier])
            }
        }
    }

    public init(level: Int32 = 0) {
        let flag: Int32 = 0x1
        let connection = _CGSDefaultConnection()
        self.identifier = CGSSpaceCreate(connection, flag, nil)
        CGSSpaceSetAbsoluteLevel(connection, self.identifier, level)
        CGSShowSpaces(connection, [self.identifier])
    }

    public func destroy() {
        guard !isDestroyed else { return }
        let connection = _CGSDefaultConnection()
        let currentNumbers = windows.map { $0.windowNumber }.filter { $0 > 0 }
        if !currentNumbers.isEmpty {
            CGSRemoveWindowsFromSpaces(connection, currentNumbers as NSArray, [self.identifier])
        }
        isDestroyed = true
        CGSHideSpaces(connection, [self.identifier])
        CGSSpaceDestroy(connection, self.identifier)
    }

    deinit {
        destroy()
    }
}

fileprivate typealias CGSConnectionID = Int32
fileprivate typealias CGSSpaceID = UInt64
@_silgen_name("_CGSDefaultConnection")
fileprivate func _CGSDefaultConnection() -> CGSConnectionID
@_silgen_name("CGSSpaceCreate")
fileprivate func CGSSpaceCreate(_ cid: CGSConnectionID, _ unknown: Int32, _ options: NSDictionary?) -> CGSSpaceID
@_silgen_name("CGSSpaceDestroy")
fileprivate func CGSSpaceDestroy(_ cid: CGSConnectionID, _ space: CGSSpaceID)
@_silgen_name("CGSSpaceSetAbsoluteLevel")
fileprivate func CGSSpaceSetAbsoluteLevel(_ cid: CGSConnectionID, _ space: CGSSpaceID, _ level: Int32)
@_silgen_name("CGSAddWindowsToSpaces")
fileprivate func CGSAddWindowsToSpaces(_ cid: CGSConnectionID, _ windows: NSArray, _ spaces: NSArray)
@_silgen_name("CGSRemoveWindowsFromSpaces")
fileprivate func CGSRemoveWindowsFromSpaces(_ cid: CGSConnectionID, _ windows: NSArray, _ spaces: NSArray)
@_silgen_name("CGSHideSpaces")
fileprivate func CGSHideSpaces(_ cid: CGSConnectionID, _ spaces: NSArray)
@_silgen_name("CGSShowSpaces")
fileprivate func CGSShowSpaces(_ cid: CGSConnectionID, _ spaces: NSArray)
