import Foundation

public actor SamplingEngine {
    private let providers: [any MetricProvider]
    private let store: TimeSeriesStore
    private var intervalSeconds: Double
    private var loopTask: Task<Void, Never>?
    private var onBatch: (@Sendable (SamplingBatch) async -> Void)?
    private let tickPublishDeadlineSeconds: Double
    private var inFlightProviderIDs = Set<String>()
    private var openTick: OpenTick?
    private var nextTickID: UInt64 = 0

    private struct OpenTick {
        let id: UInt64
        let date: Date
        var samples: [MetricSample] = []
        var failures: [ProviderFailure] = []
        var remainingProviders: Int
        var waiter: CheckedContinuation<SamplingBatch, Never>?
    }

    public init(
        providers: [any MetricProvider],
        store: TimeSeriesStore,
        intervalSeconds: Double = 2.0,
        tickPublishDeadlineSeconds: Double = 0.25,
        onBatch: (@Sendable (SamplingBatch) async -> Void)? = nil
    ) {
        self.providers = providers
        self.store = store
        self.intervalSeconds = intervalSeconds
        self.tickPublishDeadlineSeconds = tickPublishDeadlineSeconds
        self.onBatch = onBatch
    }

    public func setOnBatch(_ onBatch: (@Sendable (SamplingBatch) async -> Void)?) {
        self.onBatch = onBatch
    }

    public func start() {
        guard loopTask == nil else { return }

        loopTask = Task { [weak self] in
            guard let self else { return }
            await self.runLoop()
        }
    }

    public func stop() {
        loopTask?.cancel()
        loopTask = nil
    }

    public func sampleNow() async {
        await publish(await collect(at: Date()))
    }

    public func updateInterval(seconds: Double) async {
        intervalSeconds = min(max(seconds, 1.0), 10.0)
        for provider in providers {
            await provider.updateInterval(seconds: intervalSeconds)
        }
    }

    private func runLoop() async {
        while !Task.isCancelled {
            let tickStart = Date()
            await runTick(at: tickStart)

            let elapsed = Date().timeIntervalSince(tickStart)
            let wait = max(0.0, intervalSeconds - elapsed)
            if wait > 0 {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
    }

    /// Publishes what has arrived by the deadline, so a slow provider can't hold
    /// back everything else. Providers that miss it publish as their own batch,
    /// and a provider still running is skipped rather than sampled again.
    private func runTick(at date: Date) async {
        let readyProviders = providers.filter { !inFlightProviderIDs.contains($0.providerID) }
        guard !readyProviders.isEmpty else { return }

        nextTickID &+= 1
        let tickID = nextTickID
        inFlightProviderIDs.formUnion(readyProviders.map(\.providerID))
        openTick = OpenTick(id: tickID, date: date, remainingProviders: readyProviders.count)

        for provider in readyProviders {
            Task { [weak self] in
                let outcome = await Self.sampleOutcome(of: provider, at: date)
                await self?.providerFinished(provider.providerID, outcome: outcome, tickID: tickID, date: date)
            }
        }

        let deadlineNanoseconds = UInt64(tickPublishDeadlineSeconds * 1_000_000_000)
        let deadline = Task { [weak self] in
            try? await Task.sleep(nanoseconds: deadlineNanoseconds)
            guard !Task.isCancelled else { return }
            await self?.closeTick(tickID)
        }

        let batch = await withCheckedContinuation { continuation in
            openTick?.waiter = continuation
        }
        deadline.cancel()
        await publish(batch)
    }

    private func providerFinished(
        _ providerID: String,
        outcome: Result<[MetricSample], ProviderFailure>,
        tickID: UInt64,
        date: Date
    ) async {
        inFlightProviderIDs.remove(providerID)

        guard openTick?.id == tickID else {
            switch outcome {
            case .success(let samples):
                await publish(SamplingBatch(timestamp: date, samples: samples, failures: []))
            case .failure(let failure):
                await publish(SamplingBatch(timestamp: date, samples: [], failures: [failure]))
            }
            return
        }

        switch outcome {
        case .success(let samples):
            openTick?.samples.append(contentsOf: samples)
        case .failure(let failure):
            openTick?.failures.append(failure)
        }
        openTick?.remainingProviders -= 1
        if openTick?.remainingProviders == 0 {
            closeTick(tickID)
        }
    }

    private func closeTick(_ tickID: UInt64) {
        guard let tick = openTick, tick.id == tickID else { return }
        openTick = nil
        tick.waiter?.resume(
            returning: SamplingBatch(timestamp: tick.date, samples: tick.samples, failures: tick.failures)
        )
    }

    private func publish(_ batch: SamplingBatch) async {
        if !batch.samples.isEmpty {
            await store.append(batch.samples)
        }

        if !batch.isEmpty, let onBatch {
            await onBatch(batch)
        }
    }

    private static func sampleOutcome(
        of provider: any MetricProvider,
        at date: Date
    ) async -> Result<[MetricSample], ProviderFailure> {
        do {
            return .success(try await provider.sample(at: date))
        } catch {
            return .failure(
                ProviderFailure(
                    providerID: provider.providerID,
                    timestamp: date,
                    message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                )
            )
        }
    }

    private func collect(at date: Date) async -> SamplingBatch {
        await withTaskGroup(
            of: Result<[MetricSample], ProviderFailure>.self,
            returning: SamplingBatch.self
        ) { group in
            for provider in providers {
                group.addTask {
                    await Self.sampleOutcome(of: provider, at: date)
                }
            }

            var allSamples: [MetricSample] = []
            var failures: [ProviderFailure] = []

            for await result in group {
                switch result {
                case .success(let providerSamples):
                    allSamples.append(contentsOf: providerSamples)
                case .failure(let failure):
                    failures.append(failure)
                }
            }
            return SamplingBatch(timestamp: date, samples: allSamples, failures: failures)
        }
    }
}

#if DEBUG
public extension SamplingEngine {
    func testCollect(at date: Date) async -> SamplingBatch {
        await collect(at: date)
    }
}
#endif
