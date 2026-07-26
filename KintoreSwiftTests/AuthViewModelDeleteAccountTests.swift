// AuthViewModelDeleteAccountTests.swift
// アカウント削除の単体テスト。URLProtocolでサーバー応答を差し替え、
// AuthAPIClient経由の実際の通信経路をそのまま検証する。

import Foundation
import Testing
@testable import KintoreSwift

/// テスト用のスタブ応答を返すURLProtocol。静的状態を持つためスイートは直列実行する
private final class StubURLProtocol: URLProtocol {
    struct Stub {
        var statusCode: Int
        var data: Data
        var delay: TimeInterval
    }

    static var stub = Stub(statusCode: 204, data: Data(), delay: 0)
    static var requests: [URLRequest] = []

    static func reset(statusCode: Int, json: String = "", delay: TimeInterval = 0) {
        stub = Stub(statusCode: statusCode, data: Data(json.utf8), delay: delay)
        requests = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.append(request)
        let stub = Self.stub

        if stub.delay > 0 {
            Thread.sleep(forTimeInterval: stub.delay)
        }

        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: stub.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if stub.data.isEmpty == false {
            client?.urlProtocol(self, didLoad: stub.data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Keychainの代わりにメモリ上でトークンを保持する
private final class FakeTokenStore: AuthTokenStoring {
    private var token: String?

    init(token: String?) {
        self.token = token
    }

    func save(_ token: String) { self.token = token }
    func load() -> String? { token }
    func delete() { token = nil }
}

@Suite(.serialized)
@MainActor
struct AuthViewModelDeleteAccountTests {
    private let baseURL = URL(string: "https://example.test")!
    private let storedToken = "stored-test-token"

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    /// 保存済みトークンをmeで検証させてログイン済み状態のViewModelを作る
    private func makeLoggedInViewModel() async -> (AuthViewModel, FakeTokenStore) {
        let store = FakeTokenStore(token: storedToken)
        let viewModel = AuthViewModel(
            api: AuthAPIClient(baseURL: baseURL, session: makeSession()),
            tokenStore: store
        )

        StubURLProtocol.reset(statusCode: 200, json: #"{"id":1,"email":"user@example.com"}"#)
        await viewModel.restoreSession()
        #expect(viewModel.isAuthenticated)

        return (viewModel, store)
    }

    @Test func 削除に成功すると未ログインになりトークンが消える() async {
        let (viewModel, store) = await makeLoggedInViewModel()
        StubURLProtocol.reset(statusCode: 204)

        let succeeded = await viewModel.deleteAccount()

        #expect(succeeded)
        #expect(viewModel.isAuthenticated == false)
        #expect(viewModel.currentUser == nil)
        // 204は本文が空。デコードエラーにならずエラー表示も出ない
        #expect(viewModel.errorMessage == nil)
        #expect(store.load() == nil)
    }

    @Test func 削除はDELETEでmeを呼びトークンを付与する() async {
        let (viewModel, _) = await makeLoggedInViewModel()
        StubURLProtocol.reset(statusCode: 204)

        _ = await viewModel.deleteAccount()

        #expect(StubURLProtocol.requests.count == 1)
        let request = StubURLProtocol.requests[0]
        #expect(request.httpMethod == "DELETE")
        // Django側は末尾スラッシュ必須。URL.pathは末尾スラッシュを落とすためabsoluteStringで見る
        #expect(request.url?.absoluteString == "https://example.test/api/auth/me/")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Token \(storedToken)")
    }

    @Test func 削除に失敗したら認証情報は残る() async {
        let (viewModel, store) = await makeLoggedInViewModel()
        StubURLProtocol.reset(
            statusCode: 500,
            json: #"{"error":{"code":"ACCOUNT_DELETE_FAILED","message":"アカウントを削除できませんでした。時間をおいてもう一度お試しください。"}}"#
        )

        let succeeded = await viewModel.deleteAccount()

        #expect(succeeded == false)
        // サーバー側で消えていないのでログイン状態とトークンを維持する
        #expect(viewModel.isAuthenticated)
        #expect(store.load() == storedToken)
        #expect(viewModel.errorMessage?.hasPrefix("アカウントを削除できませんでした。") == true)
    }

    @Test func 通信できないときも認証情報は残る() async {
        let (viewModel, store) = await makeLoggedInViewModel()
        // エラーJSONを持たない応答（Renderの502など）
        StubURLProtocol.reset(statusCode: 502)

        let succeeded = await viewModel.deleteAccount()

        #expect(succeeded == false)
        #expect(viewModel.isAuthenticated)
        #expect(store.load() == storedToken)
        #expect(viewModel.errorMessage != nil)
    }

    @Test func 認証切れなら未ログインへ戻してログインを促す() async {
        let (viewModel, store) = await makeLoggedInViewModel()
        StubURLProtocol.reset(
            statusCode: 401,
            json: #"{"error":{"code":"UNAUTHORIZED","message":"認証が必要です。"}}"#
        )

        let succeeded = await viewModel.deleteAccount()

        #expect(succeeded == false)
        #expect(viewModel.isAuthenticated == false)
        #expect(store.load() == nil)
        #expect(viewModel.errorMessage == "ログインの有効期限が切れました。もう一度ログインしてください。")
    }

    @Test func 削除中の再実行はリクエストを増やさない() async {
        let (viewModel, store) = await makeLoggedInViewModel()
        StubURLProtocol.reset(statusCode: 204, delay: 0.3)

        async let firstAttempt = viewModel.deleteAccount()
        // 1回目が実行中になるまで待ってから連打を再現する
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(viewModel.isDeletingAccount)
        let secondAttempt = await viewModel.deleteAccount()
        let firstResult = await firstAttempt

        #expect(firstResult)
        #expect(secondAttempt == false)
        #expect(StubURLProtocol.requests.count == 1)
        #expect(viewModel.isDeletingAccount == false)
        #expect(store.load() == nil)
    }
}
