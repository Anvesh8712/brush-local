import CoreBluetooth
import Foundation

final class HumConnection: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published private(set) var status = "Bluetooth has not been started"
    @Published private(set) var ready = false
    @Published private(set) var connecting = false
    @Published private(set) var motorRunning = false

    var onMotion: ((Data) -> Void)?
    var onStreamEnd: (() -> Void)?
    private let sensorService = CBUUID(string: "01000000-A1D0-4989-B640-CFB64E5C34E0")
    private let rawData = CBUUID(string: "01000001-55D0-4989-B640-CFB64E5C34E0")
    private let controlID = CBUUID(string: "04000001-55D0-4989-B640-CFB64E5C34E0")
    private var central: CBCentralManager?
    private var brush: CBPeripheral?
    private var control: CBCharacteristic?
    private var streaming = false
    private let deviceService = CBUUID(string: "04000000-A1D0-4989-B640-CFB64E5C34E0")
    private let parametersID = CBUUID(string: "02000004-55D0-4989-B640-CFB64E5C34E0")
    private var parameters: CBCharacteristic?
    private var calibration: HumCalibration?
    private var calibrationReply: ((HumCalibration?) -> Void)?
    private var calibrationVectors: [SIMD3<Double>] = []
    private var calibrationToken = UUID()
    private let rememberedBrushKey = "rememberedHumPeripheral"
    private var foreground = false
    private var preferredBrush: UUID?

    static func motorState(in data: Data) -> Bool? {
        guard data.count >= 3, data.first == 0x21 else { return nil }
        // The first payload byte is a separate switch event. The second reports brushing.
        return data[data.startIndex + 2] != 0
    }

    func setForeground(_ foreground: Bool) {
        self.foreground = foreground
        if foreground {
            reconnectRememberedBrush()
        } else if connecting {
            central?.stopScan()
            if let brush { central?.cancelPeripheralConnection(brush) }
            reset("Disconnected")
        }
    }

    private func reconnectRememberedBrush() {
        guard foreground, !ready, !connecting,
              let saved = UserDefaults.standard.string(forKey: rememberedBrushKey),
              let identifier = UUID(uuidString: saved) else { return }
        beginConnection(preferred: identifier)
    }

    func prepareGuidance(_ completion: @escaping (HumCalibration?) -> Void) {
        if let calibration {
            completion(calibration)
            return
        }
        guard let brush, let parameters, ready else { completion(nil); return }
        calibrationReply = completion
        calibrationVectors.removeAll()
        let token = UUID()
        calibrationToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.calibrationToken == token else { return }
            self.finishCalibration(nil)
        }
        if parameters.isNotifying {
            requestCalibration(brush, characteristic: parameters)
        } else {
            brush.setNotifyValue(true, for: parameters)
        }
    }

    private func requestCalibration(_ brush: CBPeripheral, characteristic: CBCharacteristic) {
        let command = HumCalibration.requests[calibrationVectors.count]
        brush.writeValue(Data([command]), for: characteristic, type: .withResponse)
    }

    private func finishCalibration(_ result: HumCalibration?) {
        calibration = result
        let reply = calibrationReply
        calibrationReply = nil
        calibrationToken = UUID()
        reply?(result)
    }

    func connect() {
        beginConnection(preferred: nil)
    }

    private func beginConnection(preferred: UUID?) {
        preferredBrush = preferred
        connecting = true
        status = "Starting Bluetooth"
        if let central {
            centralManagerDidUpdateState(central)
        } else {
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    func stream(_ enabled: Bool) {
        guard let brush, let control, ready else { return }
        streaming = enabled
        brush.writeValue(Data([enabled ? 1 : 0, 0, 0x32, 1]), for: control, type: .withResponse)
    }

    private func reset(_ message: String) {
        let wasStreaming = streaming
        status = message
        ready = false
        connecting = false
        streaming = false
        motorRunning = false
        control = nil
        parameters = nil
        brush = nil
        finishCalibration(nil)
        if wasStreaming { onStreamEnd?() }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            guard connecting, brush == nil else { return }
            status = "Wake your Hum Electric nearby"
            central.scanForPeripherals(withServices: nil)
        case .poweredOff: reset("Turn on Bluetooth, then try again")
        case .unauthorized: reset("Allow Bluetooth access in Settings")
        case .unsupported: reset("Bluetooth LE is unavailable")
        default: break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        let connectable = advertisementData[CBAdvertisementDataIsConnectable] as? Bool
        guard connecting, brush == nil, connectable != false else { return }
        if let preferredBrush {
            guard peripheral.identifier == preferredBrush else { return }
        } else {
            guard name?.hasPrefix("Hum_Electric_") == true else { return }
        }
        central.stopScan()
        status = "Connecting to \(name ?? "Hum Electric")"
        brush = peripheral
        brush?.delegate = self
        central.connect(peripheral)
    }

    func cancelConnection() {
        UserDefaults.standard.removeObject(forKey: rememberedBrushKey)
        central?.stopScan()
        if let brush { central?.cancelPeripheralConnection(brush) }
        reset("Disconnected")
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === brush else { return }
        peripheral.discoverServices([sensorService, deviceService])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral === brush else { return }
        reset(error?.localizedDescription ?? "Brush disconnected")
        reconnectRememberedBrush()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral === brush else { return }
        reset(error?.localizedDescription ?? "Could not connect to brush")
    }

    private func fail(_ peripheral: CBPeripheral, _ message: String) {
        central?.cancelPeripheralConnection(peripheral)
        reset(message)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === brush else { return }
        guard let service = peripheral.services?.first(where: { $0.uuid == sensorService }), error == nil else {
            fail(peripheral, "Hum sensor service unavailable")
            return
        }
        if let device = peripheral.services?.first(where: { $0.uuid == deviceService }) {
            peripheral.discoverCharacteristics([parametersID], for: device)
        }
        peripheral.discoverCharacteristics([rawData, controlID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === brush else { return }
        let characteristics = service.characteristics ?? []
        if service.uuid == deviceService {
            parameters = characteristics.first {
                $0.uuid == parametersID && $0.properties.contains([.write, .notify])
            }
            if let parameters { peripheral.setNotifyValue(true, for: parameters) }
            return
        }
        guard let data = characteristics.first(where: { $0.uuid == rawData && $0.properties.contains(.notify) }),
              let command = characteristics.first(where: { $0.uuid == controlID && $0.properties.contains(.write) }),
              error == nil else {
            fail(peripheral, "Hum sensor characteristics unavailable")
            return
        }
        control = command
        peripheral.setNotifyValue(true, for: data)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === brush else { return }
        if characteristic.uuid == parametersID, calibrationReply != nil {
            if characteristic.isNotifying, error == nil {
                requestCalibration(peripheral, characteristic: characteristic)
            } else {
                finishCalibration(nil)
            }
            return
        }
        guard characteristic.uuid == rawData else { return }
        guard characteristic.isNotifying, error == nil else {
            fail(peripheral, "Could not subscribe to motion data")
            return
        }
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: rememberedBrushKey)
        ready = true
        connecting = false
        status = "Hum Electric connected"
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === brush, let error else { return }
        if characteristic.uuid == parametersID, calibrationReply != nil {
            finishCalibration(nil)
            return
        }
        guard characteristic.uuid == controlID else { return }
        fail(peripheral, "Sensor stream command failed: \(error.localizedDescription)")
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === brush, error == nil, let data = characteristic.value else { return }
        if characteristic.uuid == parametersID, let running = Self.motorState(in: data) {
            if motorRunning != running { motorRunning = running }
            return
        }
        if characteristic.uuid == parametersID, calibrationReply != nil,
           calibrationVectors.count < HumCalibration.requests.count,
           data.first == HumCalibration.requests[calibrationVectors.count],
           let vector = HumCalibration.readVector(data) {
            calibrationVectors.append(vector)
            if calibrationVectors.count == HumCalibration.requests.count {
                finishCalibration(calibrationVectors[0].x > 0 && calibrationVectors[0].y > 0
                    ? HumCalibration(scales: calibrationVectors[0], accelerationBias: calibrationVectors[1],
                                     rotationBias: calibrationVectors[2]) : nil)
            } else {
                requestCalibration(peripheral, characteristic: characteristic)
            }
            return
        }
        guard streaming, characteristic.uuid == rawData, data.count == 20 else { return }
        onMotion?(data)
    }
}
