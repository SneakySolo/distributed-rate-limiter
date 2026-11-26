# k6 tests

These are standalone load tests. They do not modify the Java application, Maven configuration, Docker Compose file, Nginx configuration, or existing tests.

Start the application as usual, then run the tests through Nginx:

```powershell
k6 run k6/rate-limiter.js
k6 run k6/payment-queue.js
```

To preserve per-backend counts from the `X-Backend` header, write k6's raw tagged output as well:

```powershell
docker run --rm -v "${PWD}\k6:/scripts:ro" -v "${PWD}\k6-results:/results" -w /results grafana/k6 run --out json=/results/token-raw.json /scripts/rate-limiter.js
```

The default burst is 120 requests from 10 virtual users using one shared user ID. The expected capacity is 100. Each test writes a JSON report in the current directory and prints:

- accepted requests
- rate-limited requests
- unavailable requests
- p95 and p99 request latency
- backend distribution from `X-Backend`
- over-admission count and rate

For payment completion latency, run a smaller queue-flow test with polling enabled:

```powershell
k6 run -e POLL=true -e ITERATIONS=40 k6/payment-queue.js
```

The token-bucket burst interprets over-admission as accepted requests above the configured capacity. Keep it short enough that token refill does not materially change the expected capacity. For the leaky bucket, accepted total can exceed queue capacity when the worker drains entries during the burst; interpret that value alongside queue-drain timing rather than as an automatic defect.

Useful overrides:

```powershell
k6 run -e BASE_URL=http://localhost:8000 -e VUS=10 -e ITERATIONS=120 k6/rate-limiter.js
```
