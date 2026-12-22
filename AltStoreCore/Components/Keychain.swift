//
//  Keychain.swift
//  AltStore
//
//  Created by Riley Testut on 6/4/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

import Foundation
import KeychainAccess

import AltSign

@propertyWrapper
public struct KeychainItem<Value>
{
    public let key: String
    
    public var wrappedValue: Value? {
        get {
            switch Value.self
            {
            case is Data.Type: return try? Keychain.shared.keychain.getData(self.key) as? Value
            case is String.Type: return try? Keychain.shared.keychain.getString(self.key) as? Value
            default: return nil
            }
        }
        set {
            switch Value.self
            {
            case is Data.Type: Keychain.shared.keychain[data: self.key] = newValue as? Data
            case is String.Type: Keychain.shared.keychain[self.key] = newValue as? String
            default: break
            }
        }
    }
    
    public init(key: String)
    {
        self.key = key
    }
}

public class Keychain
{
    public static let shared = Keychain()


    /// Copies anything an earlier build left in the *default* access group into
    /// the pinned one, so switching installers doesn't look like a sign-out.
    ///
    /// Copy, not move: if the two groups happen to resolve to the same place the
    /// write is a no-op, and leaving the originals behind costs a few hundred
    /// bytes but can't lose credentials if this runs half-way.
    private func migrateFromDefaultAccessGroupIfNeeded()
    {
        // Nothing to copy when we stayed on the default group — source and
        // destination would be the same keychain.
        guard self.didPinAccessGroup, !UserDefaults.standard.didMigrateKeychainAccessGroup else { return }

        let fallback = Keychain.defaultKeychain

        for key in fallback.allKeys()
        {
            // Don't clobber anything already in the pinned group.
            if (try? self.keychain.getData(key)) != nil { continue }
            guard let data = try? fallback.getData(key) else { continue }
            try? self.keychain.set(data, key: key)
        }

        UserDefaults.standard.didMigrateKeychainAccessGroup = true
    }
    
    /// Pinned to `<TeamID>.<bundleID>` instead of letting iOS pick a default.
    ///
    /// The default depends on the `keychain-access-groups` entitlement, and the
    /// two installers disagree about it: isideload signs with the provisioning
    /// profile's entitlements verbatim, which carry Apple's `<TeamID>.*`
    /// wildcard, while AltSign strips the key when the app doesn't declare it.
    /// Different defaults mean the credentials written by one installer are
    /// invisible to the other — that is why the saved Apple ID "vanished" after
    /// updating in-store.
    ///
    /// `application-identifier` is exactly `<TeamID>.<bundleID>`, which is a
    /// concrete group both entitlement shapes grant: it *is* AltSign's default,
    /// and it falls under isideload's wildcard.
    /// Pinned to `<TeamID>.<bundleID>` instead of letting iOS pick a default.
    ///
    /// The default depends on the `keychain-access-groups` entitlement, and the
    /// two installers disagree about it: isideload signs with the provisioning
    /// profile's entitlements verbatim, which carry Apple's `<TeamID>.*`
    /// wildcard, while AltSign strips the key when the app doesn't declare it.
    /// Different defaults mean credentials written under one installer are
    /// invisible under the other — that is why the saved Apple ID "vanished"
    /// after updating in-store.
    ///
    /// `application-identifier` is exactly `<TeamID>.<bundleID>`: it *is*
    /// AltSign's default, and it falls under isideload's wildcard.
    public private(set) var keychain = Keychain.defaultKeychain
    private var didPinAccessGroup = false

    private static var defaultKeychain: KeychainAccess.Keychain {
        KeychainAccess.Keychain(service: Bundle.Info.appbundleIdentifier)
            .accessibility(.afterFirstUnlock)
            .synchronizable(true)
    }

    /// Switches to the pinned group, but only after proving we can write to it.
    ///
    /// If the entitlement doesn't actually grant it — an App ID prefix that
    /// isn't the team ID, an unexpected profile — every write would fail
    /// silently and the user would be asked to sign in on every launch. Falling
    /// back to the default keychain keeps the old (inconsistent) behaviour
    /// rather than a broken one.
    private func adoptPinnedAccessGroupIfWritable()
    {
        guard let accessGroup = Keychain.pinnedAccessGroup else { return }

        let pinned = KeychainAccess.Keychain(service: Bundle.Info.appbundleIdentifier, accessGroup: accessGroup)
            .accessibility(.afterFirstUnlock)
            .synchronizable(true)

        let probeKey = "accessGroupProbe"
        do
        {
            try pinned.set("1", key: probeKey)
            guard try pinned.getString(probeKey) == "1" else { return }
            try? pinned.remove(probeKey)
        }
        catch
        {
            debugLog("[Keychain] Access group \(accessGroup) is not writable, staying on the default. \(error)")
            return
        }

        self.keychain = pinned
        self.didPinAccessGroup = true
    }


    private static var pinnedAccessGroup: String? {
        guard let app = ALTApplication(fileURL: Bundle.main.bundleURL),
              let profile = app.provisioningProfile,
              let applicationIdentifier = profile.entitlements[.applicationIdentifier] as? String,
              // A wildcard App ID would make this a group we can't write to.
              !applicationIdentifier.hasSuffix(".*")
        else { return nil }

        return applicationIdentifier
    }
    
    @KeychainItem(key: "appleIDEmailAddress")
    public var appleIDEmailAddress: String?
    
    @KeychainItem(key: "appleIDPassword")
    public var appleIDPassword: String?
    
    @KeychainItem(key: "appleIDAdsid")
    public var appleIDAdsid: String?
    
    @KeychainItem(key: "appleIDXcodeToken")
    public var appleIDXcodeToken: String?
    
    @KeychainItem(key: "signingCertificate")
    public var signingCertificate: Data?
    
    @KeychainItem(key: "signingCertificatePassword")
    public var signingCertificatePassword: String?
    
    // TODO: mahee96: remove legacy keys in later versions coz by now our migrations should be effectively moved all
    // Legacy
    @KeychainItem(key: "signingCertificatePrivateKey")
    public var signingCertificatePrivateKey: Data?
    
    // TODO: mahee96: remove legacy keys in later versions coz by now our migrations should be effectively moved all
    // Legacy
    @KeychainItem(key: "signingCertificateSerialNumber")
    public var signingCertificateSerialNumber: String?
    
    @KeychainItem(key: "identifier")
    public var identifier: String?
    
    @KeychainItem(key: "adiPb")
    public var adiPb: String?

    /// The anisette server `adiPb` belongs to, and the client info it was
    /// provisioned under (Xigua fork). adi.pb only works with both: at a server
    /// that doesn't share its state (`XiguaAnisetteServers.shareState`) it gets
    /// -45061, and Apple refuses it under another identity (-22410).
    /// FetchAnisetteDataOperation provisions again when either doesn't match;
    /// nil, as left by older builds, never matches.
    @KeychainItem(key: "adiPbServer")
    public var adiPbServer: String?

    @KeychainItem(key: "adiPbClientInfo")
    public var adiPbClientInfo: String?

    /// The letter case `adiPb`'s device identifiers were provisioned with, an
    /// `AnisetteIdentifierCase` raw value. Apple only accepts them spelled the
    /// same way. Read it through `AnisetteIdentifierCase.ofStored`, which also
    /// covers adi.pb from before this was recorded.
    @KeychainItem(key: "adiPbIDCase")
    public var adiPbIDCase: String?
    
    // for some reason authenticated cert/session/team is completely not cached, which result in logging in for every request
    // we save it here so when user logs out we can clear cached account/session/team
    public var certificate: ALTCertificate? = nil
    public var session: ALTAppleAPISession? = nil
    public var team: ALTTeam? = nil
    
    private init()
    {
        self.adoptPinnedAccessGroupIfWritable()
        self.migrateFromDefaultAccessGroupIfNeeded()
        self.migrateLegacyKeychainItems()
    }
    
    private func migrateLegacyKeychainItems()
    {
        let signingCertificateKey = "signingCertificate"
        let privateKeyKey = "signingCertificatePrivateKey"
        let serialNumberKey = "signingCertificateSerialNumber"
        
        // 1. Check if signingCertificate contains data and is NOT a PKCS#12 archive
        guard let certData = try? self.keychain.getData(signingCertificateKey), !certData.isPKCS12 else { return }
        
        // 2. Check if we have the private key
        guard let privateKey = try? self.keychain.getData(privateKeyKey) else { return }
        
        // 3. Load the raw certificate
        guard let cert = ALTCertificate(data: certData) else { return }
        cert.privateKey = privateKey
        
        // 4. Create PKCS12 data structure
        if let p12Data = cert.p12Data()
        {
            // 5. Store the new PKCS12 format in signingCertificate slot
            try? self.keychain.set(p12Data, key: signingCertificateKey)
            try? self.keychain.set("", key: "signingCertificatePassword")
            
            // 6. Clear legacy keys
            try? self.keychain.remove(privateKeyKey)
            try? self.keychain.remove(serialNumberKey)
            
            debugLog("[Keychain] Successfully migrated legacy certificate and private key to PKCS12 format and cleared legacy keys.")
        }
    }
    
    public func reset(keepCertificate: Bool = false)
    {
        self.appleIDEmailAddress = nil
        self.appleIDPassword = nil
        self.appleIDAdsid = nil
        self.appleIDXcodeToken = nil
        
        if !keepCertificate {
            // Legacy
            self.signingCertificatePrivateKey = nil
            self.signingCertificateSerialNumber = nil

            self.signingCertificate = nil
            self.signingCertificatePassword = nil
        }
        
        self.certificate = nil
        self.session = nil
        self.team = nil
    }
}
