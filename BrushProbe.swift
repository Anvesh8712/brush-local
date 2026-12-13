import CoreBluetooth
import Foundation

final class BrushProbe: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private let nameFilter: String?
    private var central: CBCentralManager!
    private var brush: CBPeripheral?
    private let streamTest: Bool
    private let calibrationTest: Bool
    private let deviceParameters = CBUUID(string: "02000004-55D0-4989-B640-CFB64E5C34E0")
    // Read-only parameter requests from the Android Hum Electric driver.
    private let calibrationRequests: [[UInt8]] = [
        [0x42, 0], [0x42, 1], [0x42, 2], [0x42, 3], [0x43], [0x47], [0x48]
    ]
    private var calibrationIndex = 0
    private let sensorService = CBUUID(string: "01000000-A1D0-4989-B640-CFB64E5C34E0")
    private let rawData = CBUUID(string: "01000001-55D0-4989-B640-CFB64E5C34E0")
    private let streamControl = CBUUID(string: "04000001-55D0-4989-B640-CFB64E5C34E0")
    private var streamStarted = false
    private var stoppingStream = false
    private var sensorPackets = 0

    init(nameFilter: String?, streamTest: Bool, calibrationTest: Bool) {
        self.nameFilter = nameFilter
        self.streamTest = streamTest
        self.calibrationTest = calibrationTest
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            print("Scanning. Wake the brush close to this Mac.")
            central.scanForPeripherals(withServices: nil)
        case .unauthorized:
            print("Grant Bluetooth access to your terminal in System Settings and retry.")
            exit(1)
        case .poweredOff:
            print("Turn on Bluetooth to start scanning.")
        case .unsupported:
            print("Bluetooth LE is unavailable.")
            exit(1)
        default:
            break
        }
    }

    func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        guard let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
                ?? peripheral.name else { return }
        print("Found \(name) (\(RSSI) dBm)")
        let isConnectable = advertisementData[CBAdvertisementDataIsConnectable] as? Bool
        guard let nameFilter, name.caseInsensitiveCompare(nameFilter) == .orderedSame,
              isConnectable != false else { return }
        central.stopScan()
        brush = peripheral
        peripheral.delegate = self
        print("Connecting to \(name)")
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        print("Connected. Discovering services.")
        peripheral.discoverServices(nil)
    }

    func centralManager(
        _ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?
    ) {
        print("Connection failed: \(error?.localizedDescription ?? "Unknown error")")
        exit(1)
    }

    func centralManager(
        _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?
    ) {
        print("Disconnected: \(error?.localizedDescription ?? "Connection closed")")
        exit(error == nil ? 0 : 1)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            print("Service discovery failed: \(error.localizedDescription)")
            return
        }
        for service in peripheral.services ?? [] {
            print("Service \(service.uuid)")
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?
    ) {
        if let error {
            print("Characteristic discovery for \(service.uuid) failed: \(error.localizedDescription)")
            return
        }
        for characteristic in service.characteristics ?? [] {
            let properties = characteristic.properties
            print("\(service.uuid)/\(characteristic.uuid) properties=0x\(String(properties.rawValue, radix: 16))")
            if properties.contains(.read) {
                peripheral.readValue(for: characteristic)
            }
            if !properties.intersection([.notify, .indicate]).isEmpty {
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?
    ) {
        let status = error?.localizedDescription ?? (characteristic.isNotifying ? "subscribed" : "inactive")
        print("\(characteristic.uuid) notifications: \(status)")
        if calibrationTest, characteristic.uuid == deviceParameters,
           characteristic.isNotifying, calibrationIndex == 0 {
            requestCalibration(peripheral, characteristic: characteristic)
        }
        guard streamTest, characteristic.uuid == rawData,
              characteristic.service?.uuid == sensorService,
              characteristic.isNotifying, !streamStarted else { return }
        guard let control = characteristic.service?.characteristics?.first(where: {
            $0.uuid == streamControl && $0.properties.contains(.write)
        }) else {
            print("Writable Hum stream control characteristic was not found.")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        streamStarted = true
        print("Starting 25-second raw sensor test. Hold still, then tilt the brush.")
        peripheral.writeValue(Data([0x01, 0x00, 0x32, 0x01]), for: control, type: .withResponse)
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self, weak peripheral] in
            guard let self, let peripheral, peripheral.state == .connected else { return }
            self.stoppingStream = true
            peripheral.writeValue(Data([0x00, 0x00, 0x32, 0x01]), for: control, type: .withResponse)
        }
    }

    private func requestCalibration(_ peripheral: CBPeripheral, characteristic: CBCharacteristic) {
        guard calibrationIndex < calibrationRequests.count else {
            print("Calibration capture complete")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        let index = calibrationIndex
        let request = calibrationRequests[index]
        print("Calibration request \(Data(request).map { String(format: "%02x", $0) }.joined())")
        peripheral.writeValue(Data(request), for: characteristic, type: .withResponse)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak peripheral] in
            guard let self, let peripheral, peripheral.state == .connected,
                  self.calibrationIndex == index else { return }
            print("Timed out waiting for calibration response")
            self.central.cancelPeripheralConnection(peripheral)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?
    ) {
        if calibrationTest, characteristic.uuid == deviceParameters, let error {
            print("Calibration request failed: \(error.localizedDescription)")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        guard characteristic.uuid == streamControl else { return }
        if let error {
            print("Stream control write failed: \(error.localizedDescription)")
        } else {
            print(stoppingStream ? "Stop command acknowledged" : "Start command acknowledged")
        }
        if stoppingStream || error != nil {
            print("Raw sensor notifications received: \(sensorPackets)")
            central.cancelPeripheralConnection(peripheral)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?
    ) {
        if streamStarted, characteristic.uuid == rawData, error == nil, characteristic.value != nil {
            sensorPackets += 1
        }
        let payload = characteristic.value?.map { String(format: "%02x", $0) }.joined()
        print("\(Date().timeIntervalSince1970) \(characteristic.uuid) \(error?.localizedDescription ?? payload ?? "No value")")
        guard calibrationTest, characteristic.uuid == deviceParameters, error == nil,
              calibrationIndex < calibrationRequests.count, let value = characteristic.value,
              value.count >= calibrationRequests[calibrationIndex].count + 12,
              value.starts(with: calibrationRequests[calibrationIndex]) else { return }
        calibrationIndex += 1
        requestCalibration(peripheral, characteristic: characteristic)
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
let streamTest = arguments.first == "--stream"
let calibrationTest = arguments.first == "--calibration"
let diagnostic = streamTest || calibrationTest
guard (arguments.count <= 1 && !diagnostic) ||
        (diagnostic && arguments.count == 2 && arguments[1].hasPrefix("Hum_Electric_")) else {
    print("Usage: swift BrushProbe.swift [exact Bluetooth name]")
    print("       swift BrushProbe.swift --stream <Hum_Electric Bluetooth name>")
    print("       swift BrushProbe.swift --calibration <Hum_Electric Bluetooth name>")
    exit(2)
}
setbuf(stdout, nil)
let probe = BrushProbe(nameFilter: arguments.last, streamTest: streamTest, calibrationTest: calibrationTest)
withExtendedLifetime(probe) { RunLoop.main.run() }
