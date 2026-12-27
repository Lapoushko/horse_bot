import Flutter
import UIKit
import Security
import AVFoundation

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var recordingPlayer: AVAudioPlayer?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    if let controller = window?.rootViewController as? FlutterViewController {
      let playback = FlutterMethodChannel(
        name: "esp32toy/recording", binaryMessenger: controller.binaryMessenger
      )
      playback.setMethodCallHandler { [weak self] call, result in
        switch call.method {
        case "stop":
          self?.recordingPlayer?.stop()
          self?.recordingPlayer = nil
          result(nil)
        case "play":
          guard let wav = call.arguments as? FlutterStandardTypedData,
                (46...160044).contains(wav.data.count) else {
            result(FlutterError(code: "invalid_recording", message: nil, details: nil))
            return
          }
          do {
            self?.recordingPlayer?.stop()
            let player = try AVAudioPlayer(data: wav.data)
            self?.recordingPlayer = player
            if player.play() {
              result(nil)
            } else {
              result(FlutterError(code: "recording_playback", message: nil, details: nil))
            }
          } catch {
            result(FlutterError(code: "recording_playback", message: nil, details: nil))
          }
        default:
          result(FlutterMethodNotImplemented)
        }
      }
      let channel = FlutterMethodChannel(
        name: "esp32toy/owner_keys", binaryMessenger: controller.binaryMessenger
      )
      channel.setMethodCallHandler { call, result in
        guard let args = call.arguments as? [String: String], let id = args["id"] else {
          result(FlutterError(code: "invalid_device", message: nil, details: nil))
          return
        }
        let query: [String: Any] = [
          kSecClass as String: kSecClassGenericPassword,
          kSecAttrService as String: "esp32toy.ble.owner",
          kSecAttrAccount as String: id
        ]
        let error = FlutterError(code: "owner_key_storage", message: nil, details: nil)
        switch call.method {
        case "read":
          var lookup = query
          lookup[kSecReturnData as String] = true
          var value: CFTypeRef?
          let status = SecItemCopyMatching(lookup as CFDictionary, &value)
          if status == errSecItemNotFound {
            result(nil)
          } else if status == errSecSuccess, let bytes = value as? Data {
            result(String(data: bytes, encoding: .utf8))
          } else {
            result(error)
          }
        case "delete":
          let status = SecItemDelete(query as CFDictionary)
          result(status == errSecSuccess || status == errSecItemNotFound ? nil : error)
        case "write":
          guard let key = args["key"] else {
            result(error)
            return
          }
          let values = [kSecValueData as String: Data(key.utf8)]
          var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
          if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = Data(key.utf8)
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
          }
          result(status == errSecSuccess ? nil : error)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}
