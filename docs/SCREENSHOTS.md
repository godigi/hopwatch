# Hopwatch Visual Tour & Screenshots

Hopwatch is designed for macOS 14+ (Sonoma, Sequoia, and Tahoe), offering both a compact menu bar companion and a detailed multi-tab diagnostic window. It natively supports macOS system appearances in both Dark and Light modes.

---

## 1. Menu Bar Dropdown
Instant telemetry at your fingertips. Click the menu bar icon anytime to inspect current latency, Wi-Fi link speed, gateway status, and root cause diagnosis without interrupting your workflow.

| Dark Mode | Light Mode |
|:---:|:---:|
| <img src="assets/dropdown-dark.png" width="340" alt="Dropdown Dark Mode" /> | <img src="assets/dropdown-light.png" width="340" alt="Dropdown Light Mode" /> |

---

## 2. Home Tab (Status & Hop Attribution)
The primary overview card clearly pinpoints root causes across the diagnostic path: **Mac ──► Router ──► ISP**, translating complex networking data into plain, zero-jargon English.

| Dark Mode | Light Mode |
|:---:|:---:|
| <img src="assets/home-dark.png" width="460" alt="Home Tab Dark Mode" /> | <img src="assets/home-light.png" width="460" alt="Home Tab Light Mode" /> |

---

## 3. Live Telemetry
Real-time, interactive latency and packet loss sparklines. Displays live RTT, moving jitter, and packet loss with cursor-snapped historical inspection.

| Dark Mode | Light Mode |
|:---:|:---:|
| <img src="assets/live-dark.png" width="460" alt="Live Telemetry Dark Mode" /> | <img src="assets/live-light.png" width="460" alt="Live Telemetry Light Mode" /> |

---

## 4. Activity & Event Journal
Chronological event timeline tracking interface transitions, Wi-Fi roaming events, outages, and recovery episodes across sleep/wake cycles.

| Dark Mode | Light Mode |
|:---:|:---:|
| <img src="assets/activity-dark.png" width="460" alt="Activity Journal Dark Mode" /> | <img src="assets/activity-light.png" width="460" alt="Activity Journal Light Mode" /> |

---

## 5. Networks & Saved Baselines
Two-column master-detail view profiling each Wi-Fi and wired network you connect to. Compares today's performance against 30-day baseline medians.

| Dark Mode | Light Mode |
|:---:|:---:|
| <img src="assets/networks-dark.png" width="460" alt="Networks Dark Mode" /> | <img src="assets/networks-light.png" width="460" alt="Networks Light Mode" /> |

---

## 6. Trends & Regressions
Deep analytics into latency distributions, bufferbloat grades, and ISP reliability over time to hold service providers accountable.

| Dark Mode | Light Mode |
|:---:|:---:|
| <img src="assets/trends-dark.png" width="460" alt="Trends Dark Mode" /> | <img src="assets/trends-light.png" width="460" alt="Trends Light Mode" /> |

---

## 7. Settings & Background Monitoring
Configure menu bar style (status dot vs. live ping), probe frequencies, notifications, LaunchAgent recorder, and privacy redaction levels.

| Dark Mode | Light Mode |
|:---:|:---:|
| <img src="assets/settings-dark.png" width="460" alt="Settings Dark Mode" /> | <img src="assets/settings-light.png" width="460" alt="Settings Light Mode" /> |

---

## 8. Full Diagnostic Window
Expanded view displaying complete diagnostic test results, suitability ratings for streaming/gaming/video calls, and raw telemetry metrics.

| Dark Mode | Light Mode |
|:---:|:---:|
| <img src="assets/main-window-dark.png" width="460" alt="Main Window Dark Mode" /> | <img src="assets/main-window-light.png" width="460" alt="Main Window Light Mode" /> |

---

## Regenerating these images

Every image here is rendered by `HopwatchGUI --gallery` from synthetic data, never from a real network history. `scripts/gallery-fixture.py` writes the fake home directory (invented networks, runs and events) and its header lists the exact commands, including the two settings that stop the app reading the real home directory and preferences. Check each new image before committing it.
