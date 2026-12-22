//
//  AppleServiceUnavailableError+AltSign.swift
//  AltStore
//
//  Xigua fork.
//

// Only these two by name: AltSign and AltStoreCore each have an ALTServerError,
// and with both modules imported there is no way to say which one is meant.
import enum AltSign.ALTServerError
import struct AltStoreCore.AppleServiceUnavailableError

extension AppleServiceUnavailableError
{
    /// Nil when a failed sign-in had another cause.
    init?(signInError error: any Error)
    {
        if let outage = error as? AppleServiceUnavailableError
        {
            self = outage
        }
        else if case .invalidResponseFormat(let page)? = error as? ALTServerError
        {
            self.init(errorPage: page)
        }
        else
        {
            return nil
        }
    }
}
