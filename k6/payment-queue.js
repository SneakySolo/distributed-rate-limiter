import http from 'k6/http';
import { check, sleep } from 'k6';
import { Counter, Rate, Trend } from 'k6/metrics';

const baseUrl = (__ENV.BASE_URL || 'http://localhost:8000').replace(/\/$/, '');
const vus = Number(__ENV.VUS || 10);
const iterations = Number(__ENV.ITERATIONS || 120);
const capacity = Number(__ENV.CAPACITY || 100);
const poll = (__ENV.POLL || 'false').toLowerCase() === 'true';
const userId = __ENV.USER_ID || 'k6-payment-shared-user';

const accepted = new Counter('accepted_requests');
const submitted = new Counter('submitted_requests');
const rateLimited = new Counter('rate_limited_requests');
const unavailable = new Counter('unavailable_requests');
const backendRequests = new Counter('backend_requests');
const backendApp1 = new Counter('backend_app1_requests');
const backendApp2 = new Counter('backend_app2_requests');
const backendApp3 = new Counter('backend_app3_requests');
const backendUnknown = new Counter('backend_unknown_requests');
const completionFailures = new Counter('completion_failures');
const requestChecks = new Rate('request_checks');
const completionTime = new Trend('payment_completion_time_ms', true);

http.setResponseCallback(http.expectedStatuses(200, 202, 429));

export const options = {
  scenarios: {
    payment_queue_burst: {
      executor: 'shared-iterations',
      vus,
      iterations,
      maxDuration: poll ? (__ENV.MAX_DURATION || '180s') : (__ENV.MAX_DURATION || '30s'),
    },
  },
  thresholds: {
    http_req_failed: ['rate<0.01'],
    http_req_duration: ['p(95)<1000', 'p(99)<2000'],
    request_checks: ['rate>0.99'],
    ...(poll ? { payment_completion_time_ms: ['p(95)<90000'] } : {}),
  },
};

function pollUntilComplete(requestId, startedAt) {
  const deadline = Date.now() + Number(__ENV.POLL_TIMEOUT_MS || 90000);
  while (Date.now() < deadline) {
    const response = http.get(`${baseUrl}/payment/status/${requestId}`, {
      tags: { algorithm: 'leaky-bucket', endpoint: 'payment-status' },
    });
    if (response.status === 200) {
      const status = JSON.parse(response.body).status;
      if (status === 'COMPLETED') {
        completionTime.add(Date.now() - startedAt);
        return true;
      }
      if (status === 'FAILED') return false;
    }
    sleep(Number(__ENV.POLL_INTERVAL_SECONDS || 0.25));
  }
  return false;
}

export default function () {
  const startedAt = Date.now();
  const response = http.post(
    `${baseUrl}/payment/process`,
    JSON.stringify({ amount: '10.00', currency: 'INR' }),
    {
      headers: {
        'Content-Type': 'application/json',
        'X-User-Id': userId,
      },
      tags: { algorithm: 'leaky-bucket', endpoint: 'payment' },
    },
  );

  const isAccepted = response.status === 202;
  const isRateLimited = response.status === 429;
  const isUnavailable = response.status === 503;
  const backend = response.headers['X-Backend'] || response.headers['x-backend'] || 'unknown';

  submitted.add(1);
  if (isAccepted) accepted.add(1);
  if (isRateLimited) rateLimited.add(1);
  if (isUnavailable) unavailable.add(1);
  backendRequests.add(1, { backend });

  requestChecks.add(check(response, {
    'status is 202 or 429': (r) => r.status === 202 || r.status === 429,
    'backend header is present': (r) => Boolean(r.headers['X-Backend'] || r.headers['x-backend']),
  }));

  if (poll && isAccepted) {
    const requestId = JSON.parse(response.body).requestId;
    if (!pollUntilComplete(requestId, startedAt)) completionFailures.add(1);
  }
}

export function handleSummary(data) {
  const metricCount = (name) => data.metrics[name] && data.metrics[name].values
    ? data.metrics[name].values.count || 0
    : 0;
  const acceptedCount = metricCount('accepted_requests');
  const attempted = metricCount('submitted_requests') || iterations;
  const overAdmission = Math.max(0, acceptedCount - capacity);
  const overAdmissionRate = attempted ? overAdmission / attempted : 0;

  const report = {
    test: 'leaky-bucket-payment-queue',
    baseUrl,
    userId,
    pollingEnabled: poll,
    attempted,
    accepted: acceptedCount,
    rateLimited: metricCount('rate_limited_requests'),
    unavailable: metricCount('unavailable_requests'),
    configuredQueueCapacity: capacity,
    overAdmission: overAdmission,
    overAdmissionRate: overAdmissionRate,
    overAdmissionNote: 'For the leaky bucket, accepted total can exceed queue capacity when the worker drains entries during the burst.',
    p95Ms: data.metrics.http_req_duration.values['p(95)'],
    p99Ms: data.metrics.http_req_duration.values['p(99)'],
    completionFailures: metricCount('completion_failures'),
    completionP95Ms: data.metrics.payment_completion_time_ms
      ? data.metrics.payment_completion_time_ms.values['p(95)']
      : null,
    backendHeaderPresent: metricCount('backend_requests'),
    backendDistribution: 'Use backend_requests tags in the JSON output for per-backend counts',
  };

  return {
    stdout: `${JSON.stringify(report, null, 2)}\n`,
    'k6-payment-summary.json': JSON.stringify(report, null, 2),
  };
}
