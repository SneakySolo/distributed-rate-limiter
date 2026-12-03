# Distributed Rate Limiter

A distributed api rate limiter built with **Java 21, Spring Boot, Maven, Redis, Lua, Docker, and Nginx**.</br>
Designed to enforce rate limits consistently across multiple application instances using shared Redis state.

---
 
## 🏗️ Architecture 

```mermaid
graph TD
    A[Client] --> B[Nginx Load Balancer]
    B --> C[App Instance 1]
    B --> D[App Instance 2]
    B --> E[App Instance 3]

    C --> F[(Redis)]
    D --> F
    E --> F

    C --> G[Token Bucket / OTP]
    D --> G
    E --> G

    C --> H[Leaky Bucket / Payment]
    D --> H
    E --> H
```

### Request Flow

```text
Client
  │
  ▼
Nginx :8000
  │
  ├──► App 1 :8080 ─┐
  ├──► App 2 :8080 ─┼──► Redis :6379
  └──► App 3 :8080 ─┘
```

All three application instances share the same Redis state, so rate limits remain consistent regardless of which instance receives a request.

---

## ⚡ Key Features

| Feature | Implementation |
|---|---|
| **Token Bucket** | OTP rate limiting |
| **Leaky Bucket** | Payment request queuing |
| **Distributed State** | Redis |
| **Atomic Rate Limiting** | Redis Lua scripts |
| **Load Balancing** | Nginx |
| **Multiple Instances** | 3 Spring Boot containers |
| **Containerized** | Docker + Docker Compose |
| **Integration Testing** | Testcontainers |

---

## 🧰 Tech Stack

<div align="center">

![Java](https://img.shields.io/badge/Java-21-orange?style=for-the-badge&logo=openjdk)
![Spring Boot](https://img.shields.io/badge/Spring_Boot-3.3.1-brightgreen?style=for-the-badge&logo=springboot)
![Redis](https://img.shields.io/badge/Redis-7-red?style=for-the-badge&logo=redis)
![Docker](https://img.shields.io/badge/Docker-Compose-blue?style=for-the-badge&logo=docker)
![Nginx](https://img.shields.io/badge/Nginx-Load_Balancer-green?style=for-the-badge&logo=nginx)
![Maven](https://img.shields.io/badge/Maven-Build-orange?style=for-the-badge&logo=apachemaven)

</div>

---

## 🚦 Rate-Limiting Configuration

### Token Bucket — OTP

- Capacity: **100 requests**
- Refill rate: **100 requests/minute**
- Bucket TTL: **300 seconds**
- Redis key: `tb:<userId>:otp`
 
### Leaky Bucket — Payment

- Queue capacity: **100 requests**
- Leak rate: **100 requests/minute**
- Worker interval: **600 ms**
- Redis-backed queue
- Returns `202 Accepted` when a payment is queued

---

## 🚀 Run the Project

### Prerequisites

- Git
- Docker Desktop
- Docker Compose
- Java 21
- Maven

### 1. Clone

```bash
git clone https://github.com/SneakySolo/distributed-rate-limiter.git
cd distributed-rate-limiter
```

### 2. Build the application

The Dockerfile expects the Spring Boot JAR to already exist in `target/`.

```bash
mvn clean package -DskipTests
```

### 3. Start the complete system

```bash
docker compose up -d --build
```

This starts:

- 3 Spring Boot application instances
- 1 Redis instance
- 1 Nginx load balancer

### ⚠️ Important: Wait ~60 Seconds

After `docker compose up -d --build`, **wait around 60 seconds before testing through Nginx**.

Nginx may start before the Spring Boot application containers are fully ready and connected. Giving the services time to initialize avoids testing while the upstream containers are still starting.

```powershell
Start-Sleep -Seconds 60
```

Then verify:

```bash
curl http://localhost:8000/health
```

Expected:

```json
{"status":"UP"}
```

---

## 🧪 Test the Rate Limiter

### OTP — Token Bucket

Send requests through Nginx:

```powershell
1..110 | ForEach-Object {
    curl -s -o $null -w "%{http_code}`n" `
    -X POST http://localhost:8000/otp/send `
    -H "X-User-Id: test-user" `
    -H "Content-Type: application/json" `
    -d '{"phoneNumber":"1234567890"}'
}
```

The first requests consume tokens from the shared Redis bucket. Once the limit is exhausted, the API returns:

```text
429 Too Many Requests
```

For a clearer presentation, run the multi-user demo. It creates three independent user IDs: a fast user who sends a burst, a steady user, and a slow user. Each user gets a separate token bucket, so the fast user is rate-limited while the others continue to be accepted.

```powershell
.\scripts\Invoke-RateLimiterDemo.ps1
```

The final summary reports accepted and rate-limited requests per user. To reproduce the original single-user stream, use:

```powershell
.\scripts\Invoke-RateLimiterDemo.ps1 -SingleUser -RequestCount 220 -IntervalMs 100
```

Use the same simple syntax for either two or three users. Put `-UserCount` first, then add only the properties you want to change:

```powershell
# Default settings with two users
.\scripts\Invoke-RateLimiterDemo.ps1 -UserCount 2

# Default settings with three users
.\scripts\Invoke-RateLimiterDemo.ps1 -UserCount 3

# Two users
.\scripts\Invoke-RateLimiterDemo.ps1 `
  -UserCount 2 `
  -FastUserRequests 150 -FastUserIntervalMs 10 `
  -SteadyUserRequests 50 -SteadyUserIntervalMs 750

# Three users
.\scripts\Invoke-RateLimiterDemo.ps1 `
  -UserCount 3 `
  -FastUserRequests 110 -FastUserIntervalMs 20 `
  -SteadyUserRequests 25 -SteadyUserIntervalMs 400 `
  -SlowUserRequests 15 -SlowUserIntervalMs 800
```

Useful options are `-UserCount 2|3`, `-FastUserRequests`, `-SteadyUserRequests`, `-SlowUserRequests`, and the matching `*IntervalMs` options. In multi-user mode, the total request count is calculated from those per-user request counts.

You can also set the actual bucket limits for the Docker demo. `-ApplyDockerConfig` recreates the application containers with the requested values before sending traffic.

Token bucket / OTP with two users:

```powershell
.\scripts\Invoke-RateLimiterDemo.ps1 `
  -Endpoint otp -UserCount 2 `
  -TokenBucketCapacity 25 -TokenBucketRefillRatePerMinute 10 `
  -FastUserRequests 30 -FastUserIntervalMs 50 `
  -SteadyUserRequests 32 -SteadyUserIntervalMs 800 `
  -ApplyDockerConfig
```

Token bucket / OTP with three users:

```powershell
.\scripts\Invoke-RateLimiterDemo.ps1 `
  -Endpoint otp -UserCount 3 `
  -TokenBucketCapacity 25 -TokenBucketRefillRatePerMinute 10 `
  -FastUserRequests 30 -FastUserIntervalMs 50 `
  -SteadyUserRequests 32 -SteadyUserIntervalMs 800 `
  -SlowUserRequests 12 -SlowUserIntervalMs 900 `
  -ApplyDockerConfig
```

Leaky bucket / payment with two users:

```powershell
.\scripts\Invoke-RateLimiterDemo.ps1 `
  -Endpoint payment -UserCount 2 `
  -LeakyBucketCapacity 25 -LeakyBucketLeakRatePerMinute 20 `
  -FastUserRequests 32 -FastUserIntervalMs 50 `
  -SteadyUserRequests 34 -SteadyUserIntervalMs 900 `
  -ApplyDockerConfig
```

Leaky bucket / payment with three users:

```powershell
.\scripts\Invoke-RateLimiterDemo.ps1 `
  -Endpoint payment -UserCount 3 `
  -LeakyBucketCapacity 25 -LeakyBucketLeakRatePerMinute 20 `
  -FastUserRequests 32 -FastUserIntervalMs 50 `
  -SteadyUserRequests 34 -SteadyUserIntervalMs 900 `
  -SlowUserRequests 12 -SlowUserIntervalMs 700 `
  -ApplyDockerConfig
```

### Payment — Leaky Bucket

```powershell
curl -i `
  -X POST http://localhost:8000/payment/process `
  -H "X-User-Id: test-user" `
  -H "Content-Type: application/json" `
  -d '{"amount":100}'
```

A successful request returns:

```text
202 Accepted
```

with a request ID that can be used to check payment status.

---

## 🔍 Verify Distribution

Nginx exposes the selected backend through the `X-Backend` response header.

```bash
curl -i http://localhost:8000/health
```

Look for:

```text
X-Backend: app1:8080
```

Repeated requests should be distributed across the three application instances while the rate-limit state remains shared through Redis.

---

## 🧹 Stop the System

```bash
docker compose down
```

To remove the Redis volume as well:

```bash
docker compose down -v
```

---

## 🧪 Testing

The project includes:

- Unit tests for Token Bucket and Leaky Bucket
- Controller tests
- Redis/Testcontainers integration tests
- Distributed atomicity tests
- Multi-instance HTTP tests

Run the test suite with:

```bash
mvn test
```

Docker Desktop must be running for Testcontainers-based tests.

---

## 🗺️ Roadmap

### Version 1 — Current

**Phase 1 + Phase 2**

- [x] Token Bucket
- [x] Leaky Bucket
- [x] Redis-backed distributed state
- [x] Atomic Redis Lua scripts
- [x] Multiple Spring Boot instances
- [x] Nginx load balancing
- [x] Docker Compose
- [x] Distributed integration testing

### Version 2

Monitoring and performance analysis will be added in the next version:

- [ ] **Prometheus** metrics
- [ ] **Grafana** dashboards
- [ ] **Redis Cluster**

---

## 📌 Project Status

**Current version: `v1.0 — Phase 2 complete`**

The current release focuses on the core distributed rate-limiting system and infrastructure. Monitoring, benchmarking, and additional observability are intentionally reserved for **Version 2**.
