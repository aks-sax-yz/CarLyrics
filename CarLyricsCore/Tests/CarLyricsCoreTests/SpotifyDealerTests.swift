import XCTest
@testable import CarLyricsCore

final class SpotifyDealerTests: XCTestCase {

    func testBase62ToGIDHexKnownVector() {
        XCTAssertEqual(SpotifyDealer.gidHex(fromBase62: "0VtMV3IYHAu7fyZmqnGE99"), "1e763423ad0e4862b20f9dbfdadc2cb7")
        XCTAssertEqual(SpotifyDealer.gidHex(fromBase62: "2HRqTpkrJO5ggZyyK6NPWz")?.count, 32)
        XCTAssertNil(SpotifyDealer.gidHex(fromBase62: ""))
        XCTAssertNil(SpotifyDealer.gidHex(fromBase62: "bad!id"))
    }

    func testParseEndpointsStripsPortAndFallsBack() {
        let data = Data(#"{"dealer":["guc3-dealer.spotify.com:443"],"spclient":["guc3-spclient.spotify.com:443"]}"#.utf8)
        let ep = SpotifyDealer.parseEndpoints(data)
        XCTAssertEqual(ep.dealerHost, "guc3-dealer.spotify.com")
        XCTAssertEqual(ep.spclientHost, "guc3-spclient.spotify.com")
        XCTAssertEqual(SpotifyDealer.parseEndpoints(Data("bad".utf8)), .fallback)
    }

    func testDealerConnectStateAndMetadataRequests() throws {
        let tokens = SpotifyLyrics.Tokens(access: "tok+1/2", client: "cli-99", expires: .distantFuture)
        let ws = SpotifyDealer.dealerURL(accessToken: tokens.access, host: "guc3-dealer.spotify.com")
        XCTAssertEqual(ws.scheme, "wss")
        XCTAssertEqual(ws.host, "guc3-dealer.spotify.com")

        let put = SpotifyDealer.connectStateRequest(
            deviceID: "deadbeef",
            connectionID: "conn-123",
            tokens: tokens,
            spclientHost: "guc3-spclient.spotify.com"
        )
        XCTAssertEqual(put.httpMethod, "PUT")
        XCTAssertEqual(put.url?.absoluteString, "https://guc3-spclient.spotify.com/connect-state/v1/devices/hobs_deadbeef")
        XCTAssertEqual(put.value(forHTTPHeaderField: "Authorization"), "Bearer tok+1/2")
        XCTAssertEqual(put.value(forHTTPHeaderField: "client-token"), "cli-99")
        XCTAssertEqual(put.value(forHTTPHeaderField: "x-spotify-connection-id"), "conn-123")

        let metaReq = try XCTUnwrap(SpotifyDealer.trackMetadataRequest(
            trackID: "0VtMV3IYHAu7fyZmqnGE99",
            tokens: tokens,
            spclientHost: "gae2-spclient.spotify.com"
        ))
        XCTAssertEqual(metaReq.url?.absoluteString, "https://gae2-spclient.spotify.com/metadata/4/track/1e763423ad0e4862b20f9dbfdadc2cb7")
        XCTAssertEqual(metaReq.value(forHTTPHeaderField: "client-token"), "cli-99")
        XCTAssertEqual(metaReq.value(forHTTPHeaderField: "Accept"), "application/json")
    }

    func testParseTrackMetadataExtractsTitleArtistsISRCAndArtwork() {
        let json = Data("""
        {
          "name": "Espresso",
          "duration": 175459,
          "artist": [{"name": "Sabrina Carpenter"}],
          "album": {
            "name": "Short n' Sweet",
            "cover_group": {
              "image": [
                {"file_id": "small111", "size": "SMALL", "width": 64},
                {"file_id": "def222", "size": "DEFAULT", "width": 300},
                {"file_id": "big333", "size": "LARGE", "width": 640}
              ]
            }
          },
          "external_id": [{"type": "isrc", "id": "USUM72403305"}]
        }
        """.utf8)
        let track = SpotifyDealer.parseTrackMetadata(json, trackID: "2HRqTpkrJO5ggZyyK6NPWz")
        XCTAssertEqual(track?.title, "Espresso")
        XCTAssertEqual(track?.artist, "Sabrina Carpenter")
        XCTAssertEqual(track?.album, "Short n' Sweet")
        XCTAssertEqual(track?.durationMs, 175_459)
        XCTAssertEqual(track?.catalogID, "2HRqTpkrJO5ggZyyK6NPWz")
        XCTAssertEqual(track?.isrc, "USUM72403305")
        XCTAssertEqual(track?.artworkURL, "https://i.scdn.co/image/def222")
        XCTAssertEqual(track?.source, .spotify)
    }

    func testParseClusterWithoutInlineTitleReturnsPendingTrack() {
        let now = Date(timeIntervalSince1970: 1_798_832_045.490)
        let json = Data("""
        {
          "timestamp": "1798832045490",
          "active_device_id": "0ec7e46e05fc552541ad95a7bc44bf0f11d8b97c",
          "player_state": {
            "timestamp": "1798832009701",
            "is_playing": true,
            "is_paused": false,
            "position_as_of_timestamp": "0",
            "duration": "175459",
            "track": {
              "uri": "spotify:track:2HRqTpkrJO5ggZyyK6NPWz",
              "metadata": { "requested_uri": "spotify:track:2HRqTpkrJO5ggZyyK6NPWz" }
            }
          }
        }
        """.utf8)
        let res = SpotifyDealer.parseClusterResponse(json, now: now)
        XCTAssertNil(res.playback)
        XCTAssertEqual(res.activeDeviceID, "0ec7e46e05fc552541ad95a7bc44bf0f11d8b97c")
        XCTAssertEqual(res.pendingTrack?.trackID, "2HRqTpkrJO5ggZyyK6NPWz")
        XCTAssertEqual(res.pendingTrack?.durationMs, 175_459)
        XCTAssertEqual(res.pendingTrack?.positionMs, 35_789)
        XCTAssertEqual(res.pendingTrack?.isPlaying, true)
    }

    func testParseClusterResponseAdvancesPositionUsingClusterTimestamp() {
        let now = Date(timeIntervalSince1970: 1_700_000_050)
        let playingJSON = Data("""
        {
          "timestamp": "1700000025000",
          "active_device_id": "iphone-abc",
          "player_state": {
            "timestamp": "1700000010000",
            "is_playing": true,
            "is_paused": false,
            "position_as_of_timestamp": "12000",
            "duration": "200040",
            "track": {
              "uri": "spotify:track:4uLU6hMCjMI75M1A2tKUQC",
              "metadata": {
                "title": "Blinding Lights",
                "artist_name": "The Weeknd",
                "artist_name:1": "Daft Punk",
                "album_title": "After Hours",
                "image_url": "spotify:image:ab67616d0000b273"
              }
            }
          }
        }
        """.utf8)

        let res = SpotifyDealer.parseClusterResponse(playingJSON, now: now)
        XCTAssertEqual(res.playback?.track.artist, "The Weeknd, Daft Punk")
        XCTAssertEqual(res.playback?.positionMs, 27_000)
        XCTAssertEqual(res.playback?.isPlaying, true)
    }

    func testParseConnectionHandshakeAndPong() {
        XCTAssertEqual(SpotifyDealer.parseMessage(Data(#"{"type":"pong"}"#.utf8)), .pong)
        let handshake = Data(#"{"type":"message","uri":"hm://pusher/v1/connections/a","headers":{"Spotify-Connection-Id":"conn-1"}}"#.utf8)
        XCTAssertEqual(SpotifyDealer.parseMessage(handshake), .connected(connectionID: "conn-1"))
    }

    func testParseOpaqueConnectStateRequestsRefresh() {
        let opaque = Data(#"{"type":"message","uri":"hm://connect-state/v1/cluster","payloads":["H4sIAAAAAAAA"]}"#.utf8)
        XCTAssertEqual(SpotifyDealer.parseMessage(opaque), .refreshNeeded(uri: "hm://connect-state/v1/cluster"))
    }
}
