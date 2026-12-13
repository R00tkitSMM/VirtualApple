//
//  ConcurrencyShims.swift
//  VirtualApple
//
//  Created by Saagar Jha on 6/12/22.
//

import Foundation

func unsafelyRunOnMainActor<T: Sendable>(_ work: @MainActor () throws -> T) rethrows -> T {
    try MainActor.assumeIsolated(work)
}
