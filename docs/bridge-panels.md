# Bridge panels

The standalone build uses the released OPLFleetBridgeKit for compatible models and the strip label. The application owns its service panels, dispatch diagnostics and preferences.

`FleetBridgeActions.swift` is a source distribution of the shared queue until the next tagged MenuBar Kit release. Edit it in the kit, then update the standalone copy from the kit checkout. From the Fleet Bridge repository root, run

```sh
cp "$KIT_CHECKOUT/Sources/OPLFleetBridgeKit/FleetBridgeActions.swift" macos/OPLFleetBridgeKit/
swift test -j 2
```

Delivery is at least once across a crash between external side effects and local acknowledgment. Consumers that support idempotency should use the command ID. Successful and refused deliveries store only the outcome under a digest of the ID for five minutes. Cancellation and transient failures leave the original command available within its time limit. A rejected sign-in requires fresh input and a new ID.
