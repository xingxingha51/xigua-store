//
//  AnisetteFailover.swift
//  AltStoreCore
//
//  Xigua fork.
//

import Foundation

/// Finds an anisette server that works, moving on from those that don't.
///
/// These are volunteer-run servers and any of them can be gone at short notice:
/// in December 2026 the default at the time was out on six days, and another one
/// shut down for good. Moving on usually costs nothing: within a group of
/// servers that share their state (`XiguaAnisetteServers.shareState`) the stored
/// adi.pb keeps working, so Apple still sees the same device and doesn't ask for
/// a verification code. That matters most for a refresh in the background, where
/// there is nobody to enter one.
///
/// The helper does the same (sideload-helper, `anisette_servers.rs`).
public struct AnisetteFailover<Output>
{
    /// Thrown by `resume` when the server is up but can't use the stored adi.pb.
    public struct StateRefused: Error
    {
        public let message: String

        public init(message: String)
        {
            self.message = message
        }
    }

    /// Gets anisette with the stored adi.pb. Costs the user nothing.
    public var resume: (_ server: String) async throws -> Output
    /// Registers a new device first. The sign-in that follows will ask for a
    /// verification code.
    public var register: (_ server: String) async throws -> Output
    /// Called for each server given up on.
    public var didFail: (_ server: String, _ reason: String) -> Void

    public init(resume: @escaping (String) async throws -> Output,
                register: @escaping (String) async throws -> Output,
                didFail: @escaping (String, String) -> Void = { _, _ in })
    {
        self.resume = resume
        self.register = register
        self.didFail = didFail
    }

    /// Works down `servers`, which should come from `XiguaAnisetteServers.tryOrder`.
    ///
    /// Servers that can use the stored adi.pb come before registering a new
    /// device anywhere, even at the preferred server: the user doesn't care which
    /// server it is, but does care about having to enter another code. Unless the
    /// preferred server doesn't share that state, i.e. they just switched to it.
    ///
    /// - Parameter stateServer: The server the stored adi.pb belongs to; nil when
    ///   there is none that can be used under the current identity.
    ///
    /// Errors that aren't the server's fault (`AnisetteProvisioner.Failure` says
    /// which are) end it at once. Otherwise the last failure is thrown.
    public func run(_ servers: [String], stateServer: String?) async throws -> (server: String, output: Output)
    {
        var lastFailure = AnisetteProvisioner.Failure.server("没有可用的服务器")
        var down: Set<String> = []
        var resumed: Set<String> = []

        func canResume(at server: String) -> Bool {
            stateServer.map { XiguaAnisetteServers.shareState($0, server) } ?? false
        }

        // Two passes over the same list. The first only looks for a server that
        // can go on with the stored adi.pb, the second also registers.
        let resumesFirst = servers.first.map(canResume) ?? false
        for registers in (resumesFirst ? [false, true] : [true])
        {
            for server in servers where !down.contains(server)
            {
                if canResume(at: server), resumed.insert(server).inserted
                {
                    do
                    {
                        return (server, try await self.resume(server))
                    }
                    catch let refusal as StateRefused
                    {
                        lastFailure = .server(refusal.message)
                    }
                    catch let failure as AnisetteProvisioner.Failure where failure.isServerSpecific
                    {
                        down.insert(server)
                        lastFailure = failure
                        self.didFail(server, failure.localizedDescription)
                        continue
                    }
                }

                guard registers else { continue }

                do
                {
                    return (server, try await self.register(server))
                }
                catch let failure as AnisetteProvisioner.Failure where failure.isServerSpecific
                {
                    down.insert(server)
                    lastFailure = failure
                    self.didFail(server, failure.localizedDescription)
                }
            }
        }

        throw lastFailure
    }
}

/// Apple's sign-in service answering with a server error.
///
/// It does so for a minute or two every now and then. AltSign reports it as an
/// "unparseable format", quoting the HTML of the error page, which reads as if
/// the app or the account were broken.
public struct AppleServiceUnavailableError: LocalizedError, Equatable
{
    public let httpStatus: Int

    public init(httpStatus: Int)
    {
        self.httpStatus = httpStatus
    }

    /// Recognises Apple's error page: `<title>503 Service Temporarily Unavailable</title>`.
    public init?(errorPage: String)
    {
        guard let title = errorPage.range(of: #"<title>\s*5\d\d\b"#, options: [.regularExpression, .caseInsensitive]),
              let status = Int(errorPage[title].suffix(3))
        else { return nil }

        self.httpStatus = status
    }

    public var errorDescription: String? {
        "苹果的登录服务暂时不可用(HTTP \(self.httpStatus)),不是你的账号或密码有问题。过几分钟再试。"
    }
}

/// Apple refusing the account information before it has seen the password
/// (-20970).
///
/// That happens for an Apple ID that doesn't exist, but since 2026-12-25 also for
/// any sign-in that doesn't name its app the way Apple wants. Apple's own text
/// blames the user's typing, and people who believe it retry until the account
/// is locked.
public struct AppleSignInRefusedError: LocalizedError, Equatable
{
    public static let code = -20970

    public init() {}

    public var errorDescription: String? {
        "苹果没有接受这次登录(\(Self.code))。这一步还没有核对密码,请先检查 Apple ID 有没有输错;没输错的话,多半是苹果又改了登录规则,请更新到最新版。不要反复重试,账号可能被锁定。"
    }
}

/// Apple turning down the device we sign in from (-29004, "possible environment
/// mismatch").
///
/// Since about 2026-12-22 it does that to many newly registered devices,
/// seemingly at random. Asking again gets the same answer; registering anew may
/// not. The helper does the same (sideload-helper, `account.rs`).
public struct AppleDeviceRefusedError: LocalizedError, Equatable
{
    public static let code = -29004

    /// How long to wait before registering yet another device; as many tries as
    /// there are waits. How many devices it takes varies: 28 of 67 were accepted
    /// on 2026-12-24, 4 of 40 on 2026-12-26. Going much faster is no use: at some
    /// 35 registrations a minute about a quarter of them failed at Apple's end.
    public static let retryDelays: [TimeInterval] = [1, 2, 3, 4, 5, 5]

    /// Whether other devices were tried. Not in the background, where nobody can
    /// enter the verification code a new device needs.
    public let triedNewDevices: Bool

    public init(triedNewDevices: Bool)
    {
        self.triedNewDevices = triedNewDevices
    }

    public var errorDescription: String? {
        let reason = "苹果拒绝了这次登录用的设备身份(\(Self.code)),不是你的账号或密码有问题。"
        return reason + (self.triedNewDevices ? "已经自动换新身份试了几次,过几分钟再登录一次。" : "请打开 App 手动刷新一次,按提示输入验证码。")
    }
}
