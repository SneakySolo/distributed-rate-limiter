import http from 'k6/http';
import { check } from 'k6';
import { Counter, Rate } from 'k6/metrics';

const baseUrl = (__ENV.BASE_URL || 'http://localhost:8000').replace(/\/$/, '');
const vus = Number(__ENV.VUS || 10);
const iterations = Number(__ENV.ITERATIONS || 120);
const capacity = Number(__ENV.CAPACITY || 100);
const userId = __ENV.USER_ID || 'k6-token-shared-user';

const accepted = new Counter('accepted_requests');
const submitted = new Counter('submitted_requests');
const rateLimited = new Counter('rate_limited_requests');
const unavailable = new Counter('unavailable_requests');
const backendRequests = new Counter('backend_requests');
const backendApp1 = new Counter('backend_app1_requests');
const backendApp2 = new Counter('backend_app2_requests');
const backendApp3 = new Counter('backend_app3_requests');
const backendUnknown = new Counter('backend_unknown_requests');
const requestChecks = new Rate('request_checks');

http.setResponseCallback(http.expectedStatuses(200, 429));

export const options = {
  scenarios: {
    token_bucket_burst: {
      executor: 'shared-iterations',
      vus,
      iterations,
      maxDuration: __ENV.MAX_DURATION || '30s',
    },
  },
  thresholds: {
    http_req_failed: ['rate<0.01'],
    http_req_duration: ['p(95)<1000', 'p(99)<2000'],
    request_checks: ['rate>0.99'],
  },
};

export default function () {
  const response = http.post(
    `${baseUrl}/otp/send`,
    JSON.stringify({ phoneNumber: '9999999999' }),
    {
      headers: {
        'Content-Type': 'application/json',
        'X-User-Id': userId,
      },
      tags: { algorithm: 'token-bucket', endpoint: 'otp' },
    },
  );

  const isAccepted = response.status === 200;
  const isRateLimited = response.status === 429;
  const isUnavailable = response.status === 503;
  const backend = response.headers['X-Backend'] || response.headers['x-backend'] || 'unknown';

  submitted.add(1);
  if (isAccepted) accepted.add(1);
  if (isRateLimited) rateLimited.add(1);
  if (isUnavailable) unavailable.add(1);
  backendRequests.add(1, { backend });

  requestChecks.add(check(response, {
    'status is 200 or 429': (r) => r.status === 200 || r.status === 429,
    'backend header is present': (r) => Boolean(r.headers['X-Backend'] || r.headers['x-backend']),
  }));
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
    test: 'token-bucket-burst',
    baseUrl,
    userId,
    attempted,
    accepted: acceptedCount,
    rateLimited: metricCount('rate_limited_requests'),
    unavailable: metricCount('unavailable_requests'),
    configuredCapacity: capacity,
    overAdmission: overAdmission,
    overAdmissionRate: overAdmissionRate,
    p95Ms: data.metrics.http_req_duration.values['p(95)'],
    p99Ms: data.metrics.http_req_duration.values['p(99)'],
    p99Ms: data.metrics.http_req_duration.values['p(99)'],
    backendHeaderPresent: metricCount('backend_requests'),
    backendDistribution: 'Use backend_requests tags in the JSON output for per-backend counts',
  };

  return {
    stdout: `${JSON.stringify(report, null, 2)}\n`,
    'k6-token-summary.json': JSON.stringify(report, null, 2),
  };
}
