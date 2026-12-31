//
//  AnisetteTests.swift
//  XiguaTests
//

import XCTest
import AltStoreCore

/// 2026-11-20 起苹果拒绝 `macOS;` 写法的身份(登录时直接 503),Android 方案的
/// Anisette 服务器在设备注册最后一步被拒(-29003)。应对办法是:身份串由我们自己
/// 发(内置一份,网站上可以远程替换),服务器只用能完成注册的那几台。
///
/// 这几组钉住它赖以成立的前提。
final class AnisetteIdentityTests: XCTestCase
{
    private let suiteName = "XiguaTests.AnisetteIdentity"
    private var defaults: UserDefaults!

    private let newerClientInfo = "<Mac1,1> <Mac OS X;28.0;27A1> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    private var newerIdentityJSON: String {
        #"{"clientInfo":"\#(newerClientInfo)","userAgent":"akd/1.0 CFNetwork/4000 Darwin/28.0.0"}"#
    }

    override func setUp()
    {
        super.setUp()
        UserDefaults().removePersistentDomain(forName: suiteName)
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown()
    {
        UserDefaults().removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    private func serverList(identity: String?) -> Data
    {
        Data(#"{"servers":[]\#(identity.map { #","identity":\#($0)"# } ?? "")}"#.utf8)
    }

    /// 苹果现在认的写法:`Mac OS X;` 加 akd。`macOS;` 从 11-20 起被 503,
    /// Xcode 身份从 9 月起被 503。
    func testBuiltInUsesTheSpellingAppleAccepts()
    {
        let clientInfo = AnisetteIdentity.builtIn.clientInfo
        XCTAssertTrue(clientInfo.contains("<Mac OS X;"))
        XCTAssertFalse(clientInfo.contains("macOS;"))
        XCTAssertTrue(clientInfo.hasSuffix("(com.apple.akd/1.0)>"))
    }

    func testBuiltInPassesItsOwnValidation()
    {
        let builtIn = AnisetteIdentity.builtIn
        XCTAssertEqual(AnisetteIdentity.validated(clientInfo: builtIn.clientInfo, userAgent: builtIn.userAgent), builtIn)
    }

    /// 这串要原样进 HTTP 头:换行(头注入)、非 ASCII、形状不对的一律不收。
    func testValidationRejectsMalformedValues()
    {
        let userAgent = AnisetteIdentity.builtIn.userAgent
        for bad in ["", "<a> <b>", "<a> <b> <c> <d>", "<a>  <b> <c>", "<a> <b> <c> ", "<> <b> <c>",
                    "<a<b> <c> <d>", "<a> <b> <c>\r\nX-Injected: 1", "<a> <b> <c>é"]
        {
            XCTAssertNil(AnisetteIdentity.validated(clientInfo: bad, userAgent: userAgent), bad)
        }

        let clientInfo = AnisetteIdentity.builtIn.clientInfo
        XCTAssertNil(AnisetteIdentity.validated(clientInfo: clientInfo, userAgent: ""))
        XCTAssertNil(AnisetteIdentity.validated(clientInfo: clientInfo, userAgent: "akd\n"))
        XCTAssertNil(AnisetteIdentity.validated(clientInfo: "<\(String(repeating: "a", count: 300))> <b> <c>", userAgent: userAgent))
    }

    func testFreshInstallUsesBuiltIn()
    {
        XCTAssertEqual(AnisetteIdentity.current(in: defaults), .builtIn)
    }

    /// 苹果下次再改规则时,改网站上的文件就能让手机换身份,不用发版。
    func testPublishedIdentityIsAdopted()
    {
        XCTAssertTrue(AnisetteIdentity.applyPublished(serverList: serverList(identity: newerIdentityJSON), to: defaults))
        XCTAssertEqual(AnisetteIdentity.current(in: defaults).clientInfo, newerClientInfo)
        XCTAssertEqual(AnisetteIdentity.current(in: defaults).userAgent, "akd/1.0 CFNetwork/4000 Darwin/28.0.0")
    }

    /// 从文件里删掉 identity 就是撤回覆盖,回到内置的。
    func testRemovingThePublishedIdentityRevertsToBuiltIn()
    {
        AnisetteIdentity.applyPublished(serverList: serverList(identity: newerIdentityJSON), to: defaults)

        XCTAssertTrue(AnisetteIdentity.applyPublished(serverList: serverList(identity: nil), to: defaults))
        XCTAssertEqual(AnisetteIdentity.current(in: defaults), .builtIn)
    }

    /// 文件写错了不能把所有手机都锁在外面:不合法的值直接忽略,保留原来那个。
    func testInvalidPublishedIdentityIsIgnored()
    {
        AnisetteIdentity.applyPublished(serverList: serverList(identity: newerIdentityJSON), to: defaults)

        for invalid in [#"{"clientInfo":"oops","userAgent":"x"}"#, #""<a> <b> <c>""#, #"{"clientInfo":"<a> <b> <c>"}"#]
        {
            XCTAssertFalse(AnisetteIdentity.applyPublished(serverList: serverList(identity: invalid), to: defaults), invalid)
            XCTAssertEqual(AnisetteIdentity.current(in: defaults).clientInfo, newerClientInfo, invalid)
        }

        XCTAssertFalse(AnisetteIdentity.applyPublished(serverList: Data("<html>502</html>".utf8), to: defaults))
        XCTAssertEqual(AnisetteIdentity.current(in: defaults).clientInfo, newerClientInfo)
    }

    /// 发布的就是内置那份时不留痕迹,以后内置的更新了能直接生效。
    func testPublishingTheBuiltInIdentityStoresNothing()
    {
        let builtIn = AnisetteIdentity.builtIn
        let json = #"{"clientInfo":"\#(builtIn.clientInfo)","userAgent":"\#(builtIn.userAgent)"}"#
        AnisetteIdentity.applyPublished(serverList: serverList(identity: json), to: defaults)

        XCTAssertNil(defaults.string(forKey: "XiguaAnisetteIdentity.clientInfo"))
        XCTAssertEqual(AnisetteIdentity.current(in: defaults), builtIn)
    }
}

final class AnisetteProvisionerTests: XCTestCase
{
    /// 和原来 FetchAnisetteDataOperation 的算法一致(CC_SHA256 加 "%02hhX",16 字节
    /// 按 UUID 读)。算法变了,已经注册过的设备在苹果那边就对不上号了。
    func testDeviceIdentifiersMatchTheOriginalDerivation()
    {
        let identifier = Data(0..<16)
        XCTAssertEqual(AnisetteProvisioner.localUserID(for: identifier),
                       "BE45CB2605BF36BEBDE684841A28F0FD43C69850A3DCE5FEDBA69928EE3A8991")
        XCTAssertEqual(AnisetteProvisioner.deviceID(for: identifier), "00010203-0405-0607-0809-0A0B0C0D0E0F")
        XCTAssertNil(AnisetteProvisioner.deviceID(for: Data(0..<8)))
    }

    /// 电脑助手(isideload)注册设备时用小写。苹果比对这两个值区分大小写:
    /// 大小写和注册时不一致,登录第一步就报 -22410。从电脑导入的账号就是栽在这里。
    func testIdentifiersCanBeSpelledTheWayTheHelperProvisionedThem()
    {
        let identifier = Data(0..<16)
        XCTAssertEqual(AnisetteProvisioner.localUserID(for: identifier, case: .lower),
                       "be45cb2605bf36bebde684841a28f0fd43c69850a3dce5fedba69928ee3a8991")
        XCTAssertEqual(AnisetteProvisioner.deviceID(for: identifier, case: .lower), "00010203-0405-0607-0809-0a0b0c0d0e0f")
        XCTAssertEqual(AnisetteIdentifierCase.ours, .upper)
    }

    /// 导入文件里写明了就照写的;电脑助手 1.0.6 没写,但只有它会带
    /// anisetteClientInfo 而不带大小写,所以按小写;更早的文件两样都没有,
    /// 那份 adi.pb 反正会被重新注册替换,不用管。
    func testImportedIdentifierCase()
    {
        XCTAssertEqual(AnisetteIdentifierCase.ofImport(declared: "lower", hasClientInfo: false), .lower)
        XCTAssertEqual(AnisetteIdentifierCase.ofImport(declared: "UPPER", hasClientInfo: true), .upper)
        XCTAssertEqual(AnisetteIdentifierCase.ofImport(declared: nil, hasClientInfo: true), .lower)
        XCTAssertEqual(AnisetteIdentifierCase.ofImport(declared: "garbage", hasClientInfo: true), .lower)
        XCTAssertNil(AnisetteIdentifierCase.ofImport(declared: nil, hasClientInfo: false))
    }

    /// xigua.27 存下的 adi.pb 带了服务器和身份标记,但没记大小写。那一版的
    /// 这类状态几乎都是从电脑助手 1.0.6 导入的,按小写;猜错了登录时会兜底重新注册。
    /// 没有标记的老 adi.pb 用之前就会被替换,大小写无所谓,按我们自己的大写。
    func testStoredIdentifierCase()
    {
        XCTAssertEqual(AnisetteIdentifierCase.ofStored(declared: "upper", hasClientInfoTag: true), .upper)
        XCTAssertEqual(AnisetteIdentifierCase.ofStored(declared: "lower", hasClientInfoTag: false), .lower)
        XCTAssertEqual(AnisetteIdentifierCase.ofStored(declared: nil, hasClientInfoTag: true), .lower)
        XCTAssertEqual(AnisetteIdentifierCase.ofStored(declared: nil, hasClientInfoTag: false), .upper)
    }

    /// 只有"苹果的查询接口没给地址"跟服务器无关,换服务器没用;其余失败都换下一台。
    func testOnlyLookupFailureIsNotServerSpecific()
    {
        XCTAssertFalse(AnisetteProvisioner.Failure.lookupFailed.isServerSpecific)
        XCTAssertTrue(AnisetteProvisioner.Failure.appleRejected(step: .finish, code: -29003, message: nil).isServerSpecific)
        XCTAssertTrue(AnisetteProvisioner.Failure.server("x").isServerSpecific)
        XCTAssertTrue(AnisetteProvisioner.Failure.timedOut.isServerSpecific)
    }

    /// 截图里那条报错的新说法。苹果的原文末尾带英文句号,拼进中文里会变成".。"。
    func testRejectionReadsCleanly()
    {
        let failure = AnisetteProvisioner.Failure.appleRejected(step: .finish, code: -29003,
                                                                message: "This action could not be completed due to possible environment mismatch.")
        XCTAssertEqual(failure.localizedDescription,
                       "苹果拒绝了这台 Anisette 服务器的设备注册(-29003):This action could not be completed due to possible environment mismatch")
    }

    // MARK: - 联网(默认跳过)

    private func skipUnlessNetworkTestsEnabled() throws
    {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["XIGUA_NETWORK_TESTS"] == "1",
                          "联网测试:设置 TEST_RUNNER_XIGUA_NETWORK_TESTS=1 才跑")
    }

    private func randomIdentifier() -> Data
    {
        Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
    }

    /// 拿 adi.pb 向服务器要头。返回 nil 表示服务器不认(-45061)。
    private func machineID(at server: String, identifier: Data, adiPb: String) async throws -> String?
    {
        var request = URLRequest(url: try XCTUnwrap(URL(string: server + "/v3/get_headers")))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["identifier": identifier.base64EncodedString(), "adi_pb": adiPb])

        let (data, _) = try await URLSession.shared.data(for: request)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: String])
        if json["result"] == "GetHeadersError"
        {
            XCTAssertTrue(json["message"]?.contains("-45061") == true, json["message"] ?? "")
            return nil
        }
        return try XCTUnwrap(json["X-Apple-I-MD-M"])
    }

    /// 列表里每一台都能用我们的身份完成注册;签发的 adi.pb 在同组的服务器上能用,
    /// 换到另一组就不认。前者是「换台不用重输验证码」的前提,后者说明分组没有漏。
    /// 走的是真实的苹果接口,但不涉及 Apple ID。
    func testEveryServerProvisionsAndSharesStateWithinItsGroup() async throws
    {
        try skipUnlessNetworkTestsEnabled()

        let addresses = XiguaAnisetteServers.builtIn.map(\.address)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for issuer in addresses
            {
                group.addTask {
                    let identifier = self.randomIdentifier()
                    let adiPb = try await AnisetteProvisioner(server: URL(string: issuer)!, identity: .builtIn, identifier: identifier).provision()
                    for server in addresses
                    {
                        let machineID = try await self.machineID(at: server, identifier: identifier, adiPb: adiPb)
                        XCTAssertEqual(machineID != nil, XiguaAnisetteServers.shareState(issuer, server), "\(issuer) → \(server)")
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    /// 截图里的报错就是这么来的:Android 方案的服务器在最后一步被苹果拒绝(-29003)。
    /// 这必须被认成"换一台再试",而不是让整个操作失败。
    /// (截图里那台 ani.sidestore.zip 后来换了方案,2026-12-22 起改用 ani.xu30.top 测。)
    func testAndroidADIServerIsRejectedAsServerSpecific() async throws
    {
        try skipUnlessNetworkTestsEnabled()

        do
        {
            _ = try await AnisetteProvisioner(server: URL(string: "https://ani.xu30.top")!, identity: .builtIn,
                                              identifier: randomIdentifier()).provision()
            XCTFail("ani.xu30.top 注册成功了:要么它换了方案,要么苹果又改了规则,该重新检查服务器列表")
        }
        catch let failure as AnisetteProvisioner.Failure
        {
            guard case .appleRejected(.finish, .some(-29003), _) = failure else { return XCTFail("意外的失败:\(failure)") }
            XCTAssertTrue(failure.isServerSpecific)
        }
    }

    /// 网站上发布的列表能解析,内容和内置的一致。不一致的话,手机拿到的服务器、
    /// 身份串会和电脑助手的不一样。
    func testPublishedListMatchesBuiltIn() async throws
    {
        try skipUnlessNetworkTestsEnabled()

        let (data, response) = try await URLSession.shared.data(from: try XCTUnwrap(URL(string: XiguaAnisetteServers.listURL)))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)

        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let addresses = try XCTUnwrap(root["servers"] as? [[String: Any]]).compactMap { $0["address"] as? String }
        XCTAssertEqual(addresses, XiguaAnisetteServers.builtIn.map(\.address))

        let suiteName = "XiguaTests.PublishedList"
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        AnisetteIdentity.applyPublished(serverList: data, to: defaults)
        XCTAssertEqual(AnisetteIdentity.current(in: defaults), .builtIn)
    }
}

final class XiguaAnisetteServersTests: XCTestCase
{
    func testNormalize()
    {
        XCTAssertEqual(XiguaAnisetteServers.normalize("ani.stikstore.app"), "https://ani.stikstore.app")
        XCTAssertEqual(XiguaAnisetteServers.normalize(" https://ani.stikstore.app/ "), "https://ani.stikstore.app")
        XCTAssertEqual(XiguaAnisetteServers.normalize("http://5.249.163.88:6969"), "http://5.249.163.88:6969")
        XCTAssertEqual(XiguaAnisetteServers.normalize(""), "")
    }

    /// 截图里那台(ani.sidestore.zip)和排在它前面的两台都在淘汰名单里;
    /// 大小写、末尾斜杠、没写 https 都认得出来。
    func testRetiredServersAreRecognisedHoweverWritten()
    {
        for address in ["https://ani.sidestore.io", "ani.sidestore.app", "HTTPS://ANI.SIDESTORE.ZIP/", "https://ani.846969.xyz"]
        {
            XCTAssertTrue(XiguaAnisetteServers.isRetired(address), address)
        }
    }

    /// 内置列表本身:地址是规范形式、没有重复、一台都不在淘汰名单里,默认就是第一台。
    func testBuiltInListIsUsable()
    {
        let addresses = XiguaAnisetteServers.builtIn.map(\.address)
        XCTAssertFalse(addresses.isEmpty)
        XCTAssertEqual(Set(addresses).count, addresses.count)
        for address in addresses
        {
            XCTAssertEqual(XiguaAnisetteServers.normalize(address), address)
            XCTAssertFalse(XiguaAnisetteServers.isRetired(address), address)
        }
        XCTAssertEqual(XiguaAnisetteServers.defaultServer, addresses[0])
        XCTAssertEqual(URL(string: XiguaAnisetteServers.listURL)?.host, "loveipa.com")
    }

    /// 老用户的本地列表:SideStore 公共列表那一套,加上从电脑导入时钉上去的 StikStore。
    /// 迁移后只剩我们的服务器、按我们的顺序,用户隐藏过的仍然隐藏。
    func testReseedKeepsOnlyOurServersInOurOrder()
    {
        let existing: [(address: String, isHidden: Bool)] = [
            ("https://ani.stikstore.app", false),
            ("https://ani.sidestore.io", false),
            ("https://ani.sidestore.zip", false),
            ("https://mac-ani.jkcoxson.com/", true),
            ("https://ani.npeg.us", false),
        ]

        let reseeded = XiguaAnisetteServers.reseed(existing: existing)
        XCTAssertEqual(reseeded.map(\.address), XiguaAnisetteServers.builtIn.map(\.address))
        XCTAssertEqual(reseeded.filter(\.isHidden).map(\.address), ["https://mac-ani.jkcoxson.com"])
    }

    /// 换台顺序:先是选中的,再是和它共用注册信息的,最后才是要重新输验证码的。
    /// 用户本地的顺序和网站上的可能不同,结果都得是这样。
    func testServersSharingStateAreTriedFirst()
    {
        let (stik, side, mac, win) = ("https://ani.stikstore.app", "https://new.ani.sidestore.io",
                                      "https://mac-ani.jkcoxson.com", "https://ani.jkcoxson.com")

        XCTAssertEqual(XiguaAnisetteServers.tryOrder([stik, side, mac, win], preferring: side), [side, stik, mac, win])
        XCTAssertEqual(XiguaAnisetteServers.tryOrder([side, stik, mac, win], preferring: mac), [mac, win, side, stik])
        XCTAssertEqual(XiguaAnisetteServers.tryOrder([side, mac, stik], preferring: side), [side, stik, mac])
        // 选中的那台已经不在列表里:从第一台开始。
        XCTAssertEqual(XiguaAnisetteServers.tryOrder([stik, mac], preferring: "https://anisette.lillq.me"), [stik, mac])
        XCTAssertEqual(XiguaAnisetteServers.tryOrder([], preferring: stik), [])
    }

    func testShareState()
    {
        XCTAssertTrue(XiguaAnisetteServers.shareState("ani.stikstore.app/", "https://new.ani.sidestore.io"))
        XCTAssertTrue(XiguaAnisetteServers.shareState("https://example.com", "https://example.com"))
        XCTAssertFalse(XiguaAnisetteServers.shareState("https://ani.stikstore.app", "https://ani.jkcoxson.com"))
        XCTAssertFalse(XiguaAnisetteServers.shareState("https://example.com", "https://example.org"))
    }

    func testReseedNeverHidesEverything()
    {
        let allHidden = XiguaAnisetteServers.builtIn.map { (address: $0.address, isHidden: true) }
        XCTAssertTrue(XiguaAnisetteServers.reseed(existing: allHidden).allSatisfy { !$0.isHidden })
    }
}

/// 2026-12 有六天默认服务器出过故障,还有一台(Lill q)直接停运。手机原来只有「注册」
/// 失败才换台;服务器首页还开着、取头返回 502 或超时的时候,整个操作就失败了。
final class AnisetteFailoverTests: XCTestCase
{
    private let stik = "https://ani.stikstore.app"
    private let side = "https://new.ani.sidestore.io"
    private let mac = "https://mac-ani.jkcoxson.com"
    private let win = "https://ani.jkcoxson.com"

    private enum Behaviour { case works, forgot, down }

    /// 跑一遍换台流程,返回用上的服务器(全都不行就是 nil)和依次做了什么。
    private func run(preferring preferred: String, stateServer: String?, _ behaviours: [String: Behaviour] = [:],
                     registering error: Error? = nil) async throws -> (server: String?, log: [String])
    {
        var log: [String] = []
        let failover = AnisetteFailover<Void>(
            resume: { server in
                log.append("resume \(server)")
                switch behaviours[server] ?? .works
                {
                case .works: return
                case .forgot: throw AnisetteFailover<Void>.StateRefused(message: "-45061")
                case .down: throw AnisetteProvisioner.Failure.server("HTTP 502")
                }
            },
            register: { server in
                log.append("register \(server)")
                if let error { throw error }
                if behaviours[server] == .down { throw AnisetteProvisioner.Failure.server("HTTP 502") }
            }
        )

        let order = XiguaAnisetteServers.tryOrder([stik, side, mac, win], preferring: preferred)
        do
        {
            return (try await failover.run(order, stateServer: stateServer).server, log)
        }
        catch let failure as AnisetteProvisioner.Failure where failure.isServerSpecific
        {
            return (nil, log)
        }
    }

    func testStoredStateIsSimplyUsed() async throws
    {
        let result = try await run(preferring: side, stateServer: side)
        XCTAssertEqual(result.server, side)
        XCTAssertEqual(result.log, ["resume \(side)"])
    }

    /// 默认服务器挂了:同组的接手,不重新注册,所以不用输验证码。后台续签靠的就是这个。
    func testAnOutageCostsNothingWhenARelatedServerIsUp() async throws
    {
        let result = try await run(preferring: side, stateServer: side, [side: .down])
        XCTAssertEqual(result.server, stik)
        XCTAssertEqual(result.log, ["resume \(side)", "resume \(stik)"])
    }

    /// 一整组都挂了才到另一组重新注册,而且不再去等已经知道挂了的。
    func testRegistersElsewhereWhenTheWholeGroupIsDown() async throws
    {
        let result = try await run(preferring: stik, stateServer: stik, [stik: .down, side: .down, mac: .down])
        XCTAssertEqual(result.server, win)
        XCTAssertEqual(result.log, ["resume \(stik)", "resume \(side)", "register \(mac)", "register \(win)"])
    }

    /// 两台都说不认识这份 adi.pb(-45061):回到选中的那台重新注册。
    func testStateNobodyKnowsIsReplacedAtThePreferredServer() async throws
    {
        let result = try await run(preferring: stik, stateServer: stik, [stik: .forgot, side: .forgot])
        XCTAssertEqual(result.server, stik)
        XCTAssertEqual(result.log, ["resume \(stik)", "resume \(side)", "register \(stik)"])
    }

    /// 用户自己换到另一组的服务器:照他选的来,不能因为旧的还能用就换回去。
    func testSwitchingToAnUnrelatedServerRegistersThere() async throws
    {
        let result = try await run(preferring: mac, stateServer: stik)
        XCTAssertEqual(result.server, mac)
        XCTAssertEqual(result.log, ["register \(mac)"])
    }

    func testWithoutStateTheFirstWorkingServerRegisters() async throws
    {
        let result = try await run(preferring: stik, stateServer: nil, [stik: .down])
        XCTAssertEqual(result.server, side)
        XCTAssertEqual(result.log, ["register \(stik)", "register \(side)"])
    }

    func testEverythingDownTriesEachServerOnce() async throws
    {
        let result = try await run(preferring: stik, stateServer: stik, [stik: .down, side: .down, mac: .down, win: .down])
        XCTAssertNil(result.server)
        XCTAssertEqual(result.log.count, 4)
    }

    /// 苹果自己 503 时换服务器没用:立刻停下,把原因原样报出去。
    func testAnAppleOutageEndsItAtOnce() async throws
    {
        do
        {
            _ = try await run(preferring: stik, stateServer: nil, registering: AppleServiceUnavailableError(httpStatus: 503))
            XCTFail("应该抛错")
        }
        catch let error as AppleServiceUnavailableError
        {
            XCTAssertEqual(error.httpStatus, 503)
        }
    }

    /// 苹果 503 时返回的真实页面(2026-12-22 抓的)。
    func testAppleOutagePageIsRecognised()
    {
        let page = """
        <html>
        <head><title>503 Service Temporarily Unavailable</title></head>
        <body>
        <center><h1>503 Service Temporarily Unavailable</h1></center>
        <hr><center>Apple</center>
        </body>
        </html>
        """
        XCTAssertEqual(AppleServiceUnavailableError(errorPage: page)?.httpStatus, 503)
        XCTAssertNil(AppleServiceUnavailableError(errorPage: "<html><head><title>403 Forbidden</title></head></html>"))
        XCTAssertNil(AppleServiceUnavailableError(errorPage: "<title>5000 apps</title>"))
        XCTAssertNil(AppleServiceUnavailableError(errorPage: ""))
    }

    /// -20970 在核对密码之前就返回,说明里不能让人去反复试密码(会锁号)。
    func testSignInRefusalDoesNotBlameThePassword()
    {
        XCTAssertEqual(AppleSignInRefusedError.code, -20970)
        let text = AppleSignInRefusedError().localizedDescription
        XCTAssertTrue(text.contains("-20970") && text.contains("不要反复重试"))
        XCTAssertFalse(text.contains("密码错"))
    }

    /// 注册时不带序列号的设备,登录时几乎都会被苹果拒绝(-29004)。
    func testRegistrationSendsTheSerialNumber() async throws
    {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RequestRecorder.self]
        RequestRecorder.last = nil

        let provisioner = AnisetteProvisioner(server: try XCTUnwrap(URL(string: "https://ani.example.com")),
                                              identity: .builtIn, identifier: Data(repeating: 1, count: 16),
                                              session: URLSession(configuration: configuration))
        _ = try? await provisioner.provision()

        let request = try XCTUnwrap(RequestRecorder.last)
        XCTAssertEqual(request.url?.host, "gsa.apple.com")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Apple-I-SRL-NO"), "C02000000000")
    }

    /// -29004 要换新设备才有用;用户看到的说明不能让人以为是账号或密码错了。
    func testDeviceRefusalSaysWhatToDo()
    {
        XCTAssertEqual(AppleDeviceRefusedError.code, -29004)
        XCTAssertEqual(AppleDeviceRefusedError.retryDelays.count, 6)

        let foreground = AppleDeviceRefusedError(triedNewDevices: true).localizedDescription
        let background = AppleDeviceRefusedError(triedNewDevices: false).localizedDescription
        XCTAssertTrue(foreground.contains("-29004") && foreground.contains("不是你的账号或密码有问题"))
        XCTAssertTrue(background.contains("打开 App"))
        XCTAssertNotEqual(foreground, background)
    }
}

/// 记下请求,然后让它失败,不真的联网。
private final class RequestRecorder: URLProtocol
{
    nonisolated(unsafe) static var last: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading()
    {
        Self.last = self.request
        self.client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}
