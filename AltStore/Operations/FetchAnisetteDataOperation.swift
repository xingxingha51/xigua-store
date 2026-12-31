//
//  FetchAnisetteDataOperation.swift
//  AltStore
//
//  Created by Riley Testut on 1/7/20.
//  Copyright © 2020 Riley Testut. All rights reserved.
//

import UIKit
import Foundation
import AltStoreCore
import AltSign

class ANISETTE_VERBOSITY: Operation {} // dummy tag iface

@objc(FetchAnisetteDataOperation)
final class FetchAnisetteDataOperation: ResultOperation<ALTAnisetteData>, OperationLogging {

    let context: OperationContext

    /// The anisette server in use.
    var url: URL?

    /// What we present to Apple instead of the server's own client info.
    /// See AnisetteIdentity for why.
    private let identity = AnisetteIdentity.current

    init(context: OperationContext) {
        self.context = context
    }

    override func main() {
        super.main()

        Task {
            do {
                try await self.execute()
            } catch {
                self.finish(.failure(error))
            }
        }
    }

    /// Works down the server list from the preferred one, see `AnisetteFailover`.
    private nonisolated func execute() async throws {
        if let error = self.context.error {
            throw error
        }

        // TODO: Pass in proper view context to show the Toast messages
        let viewContext = self.context.presentingViewController
        self.verboseLog("Client-Info: \(self.identity.clientInfo)")

        let servers = await AnisetteServersManager.shared.getActiveServerURLs().filter { URL(string: $0) != nil }
        let ordered = XiguaAnisetteServers.tryOrder(servers, preferring: UserDefaults.standard.menuAnisetteURL)
        guard let preferred = ordered.first else {
            throw NSError(domain: "AnisetteError", code: 0, userInfo: [NSLocalizedDescriptionKey: "No anisette servers configured."])
        }

        let failover = AnisetteFailover<ALTAnisetteData>(
            resume: { try await self.resume(at: $0) },
            register: { try await self.register(at: $0) },
            didFail: { address, reason in
                self.debugLog("Anisette server \(address) failed: \(reason)")
                self.showToast(viewContext, "\(Self.displayName(address)) 用不了(\(reason)),换下一台试试…")
            }
        )

        do {
            let (server, anisetteData) = try await failover.run(ordered, stateServer: self.storedStateServer)
            if server != preferred {
                self.showToast(viewContext, "改用 Anisette 服务器 \(Self.displayName(server))")
            }
            self.finish(.success(anisetteData))
        } catch {
            // Whatever adi.pb there is still belongs to the server we started from.
            UserDefaults.standard.menuAnisetteURL = preferred

            guard let failure = error as? AnisetteProvisioner.Failure, failure.isServerSpecific else { throw error }

            // A corrected list, or identity, may already be published.
            Task {
                await AnisetteServersManager.shared.syncOnFailureIfNeeded()
            }
            throw OperationError.provisioningError(result: "试过的 Anisette 服务器都不能用", message: "(最后一台:\(failure.localizedDescription))")
        }
    }

    private static func displayName(_ address: String) -> String {
        URL(string: address)?.host ?? address
    }

    private func showToast(_ viewContext: UIViewController?, _ message: String) {
        guard let viewContext else { return }
        Task { @MainActor in
            ToastView(text: message, detailText: nil).show(in: viewContext)
        }
    }

    /// Makes `address` the server in use, once its front page answers.
    private func connect(to address: String) async throws {
        guard let url = URL(string: address) else {
            throw AnisetteProvisioner.Failure.server("地址不对")
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 10

        let (_, response) = try await self.serverData(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            throw AnisetteProvisioner.Failure.server("HTTP \(status)")
        }

        self.url = url
        UserDefaults.standard.menuAnisetteURL = address
        self.verboseLog("Anisette URL: \(address)")
    }

    /// A request to the anisette server. Not getting through to it is that
    /// server's failure, so that the next one is tried.
    private func serverData(for request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await URLSession.shared.data(for: request)
        } catch let error as URLError where error.code != .cancelled {
            throw AnisetteProvisioner.Failure.server(error.localizedDescription)
        }
    }

    // MARK: - V3

    private struct DeviceIdentifier {
        let base64: String
        let data: Data
    }

    private typealias StateRefused = AnisetteFailover<ALTAnisetteData>.StateRefused

    /// The server the stored adi.pb belongs to, if it can be used under the
    /// current identity.
    private var storedStateServer: String? {
        let keychain = Keychain.shared
        guard keychain.adiPb != nil, let server = keychain.adiPbServer else { return nil }
        guard keychain.adiPbClientInfo == self.identity.clientInfo else {
            self.verboseLog("adi.pb was issued under \(keychain.adiPbClientInfo ?? "an unrecorded identity"); provisioning again")
            return nil
        }
        return XiguaAnisetteServers.normalize(server)
    }

    /// Anisette from the stored adi.pb, which `address` issued or shares.
    private func resume(at address: String) async throws -> ALTAnisetteData {
        try await self.connect(to: address)

        let keychain = Keychain.shared
        guard let adiPb = keychain.adiPb, try await self.isV3Server() else {
            throw StateRefused(message: "没有可用的 adi.pb")
        }

        let anisetteData = try await self.fetchAnisetteV3(identifier: try self.deviceIdentifier(), adiPb: adiPb)

        let server = XiguaAnisetteServers.normalize(address)
        if keychain.adiPbServer.map(XiguaAnisetteServers.normalize) != server {
            self.debugLog("Using adi.pb from \(keychain.adiPbServer ?? "?") at \(server)")
            keychain.adiPbServer = server
        }
        return anisetteData
    }

    /// Anisette after provisioning a new device at `address`. The stored adi.pb
    /// is kept until the new one has been issued.
    private func register(at address: String) async throws -> ALTAnisetteData {
        try await self.connect(to: address)

        guard try await self.isV3Server() else {
            return try await self.handleV1()
        }

        let identifier = try self.deviceIdentifier()
        let keychain = Keychain.shared
        let server = XiguaAnisetteServers.normalize(address)

        self.verboseLog("Provisioning at \(server)")
        let adiPb = try await AnisetteProvisioner(server: self.url!, identity: self.identity, identifier: identifier.data).provision()
        keychain.adiPb = adiPb
        keychain.adiPbServer = server
        keychain.adiPbClientInfo = self.identity.clientInfo
        keychain.adiPbIDCase = AnisetteIdentifierCase.ours.rawValue
        self.debugLog("Provisioning succeeded at \(server)")

        do {
            return try await self.fetchAnisetteV3(identifier: identifier, adiPb: adiPb)
        } catch let refusal as StateRefused {
            // Its own, moments ago: something is wrong with this server.
            throw AnisetteProvisioner.Failure.server(refusal.message)
        }
    }

    /// The identifier anisette is generated for, created on first use.
    private func deviceIdentifier() throws -> DeviceIdentifier {
        if let stored = Keychain.shared.identifier,
           let data = Data(base64Encoded: stored), data.count >= 16 {
            return DeviceIdentifier(base64: stored, data: data)
        }

        self.verboseLog("Generating identifier")
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            self.debugLog("ERROR GENERATING IDENTIFIER!!! \(status)")
            throw OperationError.provisioningError(result: "Couldn't generate identifier", message: nil)
        }

        let data = Data(bytes)
        let base64 = data.base64EncodedString()
        Keychain.shared.identifier = base64
        // An adi.pb belongs to the identifier it was provisioned for.
        Keychain.shared.adiPb = nil
        return DeviceIdentifier(base64: base64, data: data)
    }

    /// V3 servers answer /v3/client_info. What they report there is no longer
    /// sent to Apple, but it is logged: it shows what kind of server this is.
    private func isV3Server() async throws -> Bool {
        var request = URLRequest(url: self.url!.appendingPathComponent("v3").appendingPathComponent("client_info"))
        request.timeoutInterval = 15

        let (data, _) = try await self.serverData(for: request)

        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            // An error page: the server is down even though its front page answered.
            throw AnisetteProvisioner.Failure.server("/v3/client_info 返回的不是 JSON")
        }

        guard let serverClientInfo = json["client_info"] as? String else { return false }

        self.verboseLog("Server is V3. It reports Client-Info: \(serverClientInfo), User-Agent: \(json["user_agent"] as? String ?? "none")")
        return true
    }

    private func fetchAnisetteV3(identifier: DeviceIdentifier, adiPb: String) async throws -> ALTAnisetteData {
        self.verboseLog("Fetching anisette V3")
        var request = URLRequest(url: self.url!.appendingPathComponent("v3").appendingPathComponent("get_headers"))
        request.timeoutInterval = 15
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "identifier": identifier.base64,
            "adi_pb": adiPb
        ], options: [])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await self.serverData(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            throw AnisetteProvisioner.Failure.server("HTTP \(status)")
        }
        return try self.extractAnisetteData(data, response as? HTTPURLResponse, v3: true, identifier: identifier)
    }

    // MARK: - COMMON

    private func extractAnisetteData(_ data: Data, _ response: HTTPURLResponse?, v3: Bool, identifier: DeviceIdentifier? = nil) throws -> ALTAnisetteData {
        // make sure this JSON is in the format we expect
        guard let json = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: String] else {
            if v3 {
                throw AnisetteProvisioner.Failure.server("返回的不是 anisette 数据")
            } else {
                throw OperationError.anisetteV1Error(message: "Invalid anisette (the returned data may not be in JSON)")
            }
        }

        if v3, json["result"] == "GetHeadersError" {
            let message = json["message"]
            self.debugLog("Error getting V3 headers: \(message ?? "no message")")
            // -45061: the server has no record of this adi.pb. Anything else is
            // trouble at its end, which is no reason to give up our device.
            if let message, message.contains("-45061") {
                throw StateRefused(message: message)
            }
            throw AnisetteProvisioner.Failure.server(message ?? "GetHeadersError")
        }

        // The same one the device was registered with (see AnisetteIdentity).
        var formattedJSON: [String: String] = ["deviceSerialNumber": AnisetteIdentity.serialNumber]
        if let machineID = json["X-Apple-I-MD-M"] { formattedJSON["machineID"] = machineID }
        if let oneTimePassword = json["X-Apple-I-MD"] { formattedJSON["oneTimePassword"] = oneTimePassword }
        if let routingInfo = json["X-Apple-I-MD-RINFO"] { formattedJSON["routingInfo"] = routingInfo }

        if v3, let identifier {
            // Spelled as when the adi.pb was provisioned, or Apple answers -22410.
            let idCase = AnisetteIdentifierCase.ofStored(declared: Keychain.shared.adiPbIDCase,
                                                         hasClientInfoTag: Keychain.shared.adiPbClientInfo != nil)
            formattedJSON["deviceDescription"] = self.identity.clientInfo
            formattedJSON["localUserID"] = AnisetteProvisioner.localUserID(for: identifier.data, case: idCase)
            formattedJSON["deviceUniqueIdentifier"] = AnisetteProvisioner.deviceID(for: identifier.data, case: idCase)

            // Generate date stuff on client
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = TimeZone.init(secondsFromGMT: 0)
            formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
            let dateString = formatter.string(from: Date())
            formattedJSON["date"] = dateString
            formattedJSON["locale"] = Locale.current.identifier
            formattedJSON["timeZone"] = TimeZone.current.abbreviation()
        } else {
            if let deviceDescription = json["X-MMe-Client-Info"] { formattedJSON["deviceDescription"] = deviceDescription }
            if let localUserID = json["X-Apple-I-MD-LU"] { formattedJSON["localUserID"] = localUserID }
            if let deviceUniqueIdentifier = json["X-Mme-Device-Id"] { formattedJSON["deviceUniqueIdentifier"] = deviceUniqueIdentifier }

            if let date = json["X-Apple-I-Client-Time"] { formattedJSON["date"] = date }
            if let locale = json["X-Apple-Locale"] { formattedJSON["locale"] = locale }
            if let timeZone = json["X-Apple-I-TimeZone"] { formattedJSON["timeZone"] = timeZone }
        }

        if let response = response,
           let version = response.value(forHTTPHeaderField: "Implementation-Version") {
            self.verboseLog("Implementation-Version: \(version)")
        } else { self.verboseLog("No Implementation-Version header") }

        self.verboseLog("Anisette used: \(formattedJSON)")
        self.verboseLog("Original JSON: \(json)")
        guard let anisette = ALTAnisetteData(json: formattedJSON) else {
            self.debugLog("Anisette is invalid!!!!")
            if v3 {
                throw AnisetteProvisioner.Failure.server("返回的 anisette 数据不完整")
            } else {
                throw OperationError.anisetteV1Error(message: "Invalid anisette (the returned data may not have all the required fields)")
            }
        }

        self.debugLog("Anisette is valid!")
        return anisette
    }

    // MARK: - V1

    private func handleV1() async throws -> ALTAnisetteData {
        self.verboseLog("Server is V1")

        if UserDefaults.shared.trustedServerURL == AnisetteManager.currentURLString {
            self.verboseLog("Server has already been trusted, fetching anisette")
            return try await self.fetchAnisetteV1()
        }

        self.debugLog("Alerting user about outdated server")

        let proceed: Bool = await withCheckedContinuation { continuation in
            Task { @MainActor in
                let alert = UIAlertController(title: "WARNING: Outdated anisette server", message: "We've detected you are using an older anisette server. Using this server has a higher likelihood of locking your account and causing other issues. Are you sure you want to continue?", preferredStyle: UIAlertController.Style.alert)
                alert.addAction(UIAlertAction(title: "Continue", style: UIAlertAction.Style.destructive, handler: { _ in
                    continuation.resume(returning: true)
                }))
                alert.addAction(UIAlertAction(title: "Cancel", style: UIAlertAction.Style.cancel, handler: { _ in
                    continuation.resume(returning: false)
                }))

                let keyWindow = UIApplication.shared.windows.filter { $0.isKeyWindow }.first
                if let presentingController = keyWindow?.rootViewController?.presentedViewController {
                    presentingController.present(alert, animated: true)
                } else {
                    keyWindow?.rootViewController?.present(alert, animated: true)
                }
            }
        }

        guard proceed else {
            self.debugLog("Cancelled anisette operation")
            throw OperationError.cancelled
        }

        self.verboseLog("Fetching anisette via V1")
        UserDefaults.shared.trustedServerURL = AnisetteManager.currentURLString
        return try await self.fetchAnisetteV1()
    }

    private func fetchAnisetteV1() async throws -> ALTAnisetteData {
        self.verboseLog("Fetching anisette V1")
        let (data, response) = try await URLSession.shared.data(from: self.url!)
        return try self.extractAnisetteData(data, response as? HTTPURLResponse, v3: false)
    }
}
