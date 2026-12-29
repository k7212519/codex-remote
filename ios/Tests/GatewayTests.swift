#if targetEnvironment(simulator)
    import Foundation
    import Testing
    @testable import Remote

    struct GatewayTests {
        static var fixture: URL {
            URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appending(path: ".local/ios-fixture/pair.local.json")
        }

        @Test(.enabled(if: FileManager.default.fileExists(atPath: fixture.path)))
        func loopback() async throws {
            let file = Self.fixture
            defer { try? FileManager.default.removeItem(at: file) }
            let data = try Data(contentsOf: file)
            struct Grant: Decodable { let pairingURL, pin, password: String }
            let grant = try JSONDecoder().decode(Grant.self, from: data)
            let code = try PairCode.parse(grant.pairingURL).entering(grant.pin)
            guard URL(string: code.address)?.host == "127.0.0.1" else { throw Failure("测试只支持回环地址") }
            let password = grant.password
            let wrong = Gateway(address: code.address, fingerprint: String(repeating: "0", count: 64))
            await #expect(throws: Failure.self) { let _: Receipt = try await wrong.get("info") }
            let pc = try await Gateway.pair(code, name: "Simulator")
            let api = Gateway(address: pc.address, fingerprint: pc.fingerprint, token: pc.token)
            do {
                let _: Receipt = try await api.get("access")
                Issue.record("密码保护未生效")
            } catch let error as Failure { #expect(error.status == 423) }
            try await api.unlock(password)
            let catalog: Catalog = try await api.get("threads")
            #expect(catalog.threads.map(\.id) == ["test"])
            let _: Receipt = try await api.post("select", ["threadId": "test"])
            let snapshot = try await api.poll(after: nil)
            #expect(snapshot?.threads.first?.id == "test")
            let idle = try await api.poll(after: snapshot)
            #expect(idle?.sync == "idle")
            #expect(idle?.threads.first?.id == "test")
            let delta: Snapshot = try await api.get(
                "state", ["delta": "1", "after": String(try #require(idle).version)])
            #expect(delta.sync == "delta")
            #expect(delta.merged(with: idle)?.threads.first?.id == "test")
            let list = try await api.poll(after: nil, listOnly: true)
            #expect(list?.threads.isEmpty == true)
            let fileToSend = try Attachment.stage(Data("example".utf8), name: "test+file.txt")
            defer { fileToSend.remove() }
            let key = try await api.upload(fileToSend, to: "test")
            try await api.delete("attachments", ["threadId": "test", "id": key])
            let _: Receipt = try await api.post("command", Command(threadId: "test", op: "start", text: "fixture"))
            try await api.lock()
            await #expect(throws: Failure.self) { let _: Catalog = try await api.get("threads") }
            try await api.unlock(password)
            try await api.delete("session")
            do {
                let _: Receipt = try await api.get("access")
                Issue.record("仍然拥有访问权限")
            } catch let error as Failure { #expect(error.status == 401) }
        }
    }
#endif
