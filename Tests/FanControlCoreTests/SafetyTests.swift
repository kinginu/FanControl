import Foundation
import Testing
@testable import FanControlCore

@Suite("Non-finite guard", .tags(.safety, .control))
struct NonFiniteGuardTests {
    let fan = FanDevice(id: 0, name: "Fan 1", minRPM: 1000, maxRPM: 5000)

    @Test func nonFiniteThresholdsOrReadingFailLoud() {
        let cases: [(Double, Double, Double?)] = [
            (.nan, 80, 50), (40, .nan, 50), (.infinity, 80, 50), (40, -.infinity, 50),
            (40, 80, .nan), (40, 80, .infinity), (40, 80, -.infinity),
            (.nan, .nan, nil),
        ]
        for (start, maxTemp, reading) in cases {
            let mode = FanControlMode.sensor(sensorKey: "Tp09", startTemperature: start, maxTemperature: maxTemp)
            #expect(FanControlEngine.targetRPM(for: mode, fan: fan, sensorTemperature: reading) == 5000, "start=\(start) max=\(maxTemp) reading=\(String(describing: reading))")
        }
        // Finite values are unaffected.
        let ok = FanControlMode.sensor(sensorKey: "Tp09", startTemperature: 40, maxTemperature: 80)
        #expect(FanControlEngine.targetRPM(for: ok, fan: fan, sensorTemperature: 60) == 3000)
    }
}

@Suite("Emergency latch", .tags(.safety))
struct EmergencyLatchTests {
    let fan = FanDevice(id: 0, name: "Fan 1", minRPM: 1000, maxRPM: 5000)
    let policy = SafetyPolicy(emergencyTemperature: 95, alertHysteresis: 5)

    private func cpu(_ t: Double) -> [SensorReading] { [SensorReading(id: "Tp01", name: "CPU", temperature: t)] }

    @Test func latchOnOffWithHysteresis() {
        var evaluator = AlertEvaluator()
        #expect(!evaluator.isEmergencyActive)
        #expect(evaluator.evaluateEmergency(sensors: cpu(94.9), policy: policy) == false)
        #expect(evaluator.evaluateEmergency(sensors: cpu(95), policy: policy) == true)
        #expect(evaluator.isEmergencyActive)
        // Inside the band: stays on.
        #expect(evaluator.evaluateEmergency(sensors: cpu(92), policy: policy) == true)
        #expect(evaluator.evaluateEmergency(sensors: cpu(90.1), policy: policy) == true)
        // No relevant sensor: state kept.
        #expect(evaluator.evaluateEmergency(sensors: [], policy: policy) == true)
        #expect(evaluator.evaluateEmergency(sensors: [SensorReading(id: "Tp01", name: "CPU", temperature: .nan)],
                                                  policy: policy) == true)
        // Off at threshold - hysteresis.
        #expect(evaluator.evaluateEmergency(sensors: cpu(90), policy: policy) == false)
        #expect(!evaluator.isEmergencyActive)
        // Inside the band from below: stays off.
        #expect(evaluator.evaluateEmergency(sensors: cpu(94), policy: policy) == false)
    }

    @Test func latchIndependentOfHighTemperatureAlert() {
        var evaluator = AlertEvaluator()
        #expect(evaluator.evaluateHighTemperature(sensors: cpu(91), policy: policy) == true)
        #expect(evaluator.evaluateEmergency(sensors: cpu(91), policy: policy) == false)
    }

    @Test func planUsesLatchedState() {
        let profile = FanProfile(name: "auto")
        // Below threshold but latched on: all fans max.
        #expect(FanControlEngine.plan(profile: profile, fans: [fan], sensors: cpu(92), policy: policy,
                                             isEmergency: true)[0] == .some(5000))
        // Above threshold but caller says off: profile applies (automatic = nil).
        #expect(FanControlEngine.plan(profile: profile, fans: [fan], sensors: cpu(99), policy: policy,
                                             isEmergency: false)[0] == .some(nil))
        // nil keeps the stateless behaviour.
        #expect(FanControlEngine.plan(profile: profile, fans: [fan], sensors: cpu(99), policy: policy)[0] == .some(5000))
        #expect(FanControlEngine.plan(profile: profile, fans: [fan], sensors: cpu(92), policy: policy)[0] == .some(nil))
    }
}

@Suite("Emergency override and Automatic", .tags(.safety, .profiles))
struct EmergencyAutomaticTests {
    let fans = [FanDevice(id: 0, name: "Left", minRPM: 2317, maxRPM: 6800),
                FanDevice(id: 1, name: "Right", minRPM: 2317, maxRPM: 6800)]
    let policy = SafetyPolicy(emergencyTemperature: 95, alertHysteresis: 5)
    let allMax: [Int: Int?] = [0: 6800, 1: 6800]
    let allAutomatic: [Int: Int?] = [0: nil, 1: nil]

    private func cpu(_ t: Double) -> [SensorReading] { [SensorReading(id: "Tp01", name: "CPU", temperature: t)] }

    @Test func appliesToEveryProfileButBuiltInAutomatic() {
        #expect(!FanControlEngine.emergencyApplies(to: .automatic()))
        for profile in [FanProfile.constantQuiet(), .constantHigh(), .max(), .boost(), FanProfile(name: "auto")] {
            #expect(FanControlEngine.emergencyApplies(to: profile), "\(profile.name)")
        }
    }

    @Test func automaticIgnoresLatchedEmergency() {
        #expect(FanControlEngine.plan(profile: .automatic(), fans: fans, sensors: cpu(99), policy: policy,
                                      isEmergency: true) == allAutomatic)
    }

    @Test func automaticIgnoresStatelessEmergency() {
        #expect(FanControlEngine.plan(profile: .automatic(), fans: fans, sensors: cpu(99), policy: policy) == allAutomatic)
    }

    @Test func otherProfilesStillGetMax() {
        // A profile whose fans are all automatic but which is not the built-in Automatic still gets max.
        for profile in [FanProfile.constantQuiet(), .max(), FanProfile(name: "auto")] {
            #expect(FanControlEngine.plan(profile: profile, fans: fans, sensors: cpu(92), policy: policy,
                                          isEmergency: true) == allMax, "\(profile.name)")
            #expect(FanControlEngine.plan(profile: profile, fans: fans, sensors: cpu(99), policy: policy) == allMax,
                    "\(profile.name)")
        }
    }

    @Test func switchingToAndFromAutomaticWhileHot() {
        var evaluator = AlertEvaluator()
        // Hot under Automatic: the latch turns on, the override does not engage.
        var latched = evaluator.evaluateEmergency(sensors: cpu(96), policy: policy)
        #expect(latched)
        #expect(FanControlEngine.plan(profile: .automatic(), fans: fans, sensors: cpu(96), policy: policy,
                                      isEmergency: latched) == allAutomatic)
        // Inside the hysteresis band the latch stays on: switching away from Automatic engages at once.
        latched = evaluator.evaluateEmergency(sensors: cpu(92), policy: policy)
        #expect(latched)
        #expect(FanControlEngine.plan(profile: .constantQuiet(), fans: fans, sensors: cpu(92), policy: policy,
                                      isEmergency: latched) == allMax)
        // Back to Automatic with the latch still on: the override is released.
        latched = evaluator.evaluateEmergency(sensors: cpu(91), policy: policy)
        #expect(latched)
        #expect(FanControlEngine.plan(profile: .automatic(), fans: fans, sensors: cpu(91), policy: policy,
                                      isEmergency: latched) == allAutomatic)
        // Cooling below the band turns the latch off; the profile applies again.
        latched = evaluator.evaluateEmergency(sensors: cpu(90), policy: policy)
        #expect(!latched)
        #expect(FanControlEngine.plan(profile: .constantQuiet(), fans: fans, sensors: cpu(90), policy: policy,
                                      isEmergency: latched) == [0: 3000, 1: 3000])
    }
}
