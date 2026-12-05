<div align="center">

<h1>Traffic Profile Manager</h1>

<p><strong>Find and configure a zapret2 profile for your connection.</strong></p>

<p>
  <img alt="Windows 10 and 11" src="https://img.shields.io/badge/Windows-10%20%7C%2011-0078D4?style=flat-square">
  <a href="https://github.com/ArcheKaren/Traffic-Profile-Manager/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/ArcheKaren/Traffic-Profile-Manager.svg?style=flat-square&amp;label=release"></a>
  <a href="https://github.com/ArcheKaren/Traffic-Profile-Manager/actions/workflows/validate.yml"><img alt="Project checks" src="https://github.com/ArcheKaren/Traffic-Profile-Manager/actions/workflows/validate.yml/badge.svg?branch=main"></a>
  <img alt="PowerShell 5.1 or newer" src="https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?style=flat-square">
  <a href="LICENSE"><img alt="MIT license for project code" src="https://img.shields.io/badge/license-MIT-F0C040?style=flat-square"></a>
</p>

<p>
  <a href="https://github.com/ArcheKaren/Traffic-Profile-Manager/releases/latest/download/TrafficProfileManager.zip"><img alt="Download for Windows — ZIP" src="media/download-en.svg" width="260" height="44"></a>
</p>

<p>
  <a href="https://github.com/ArcheKaren/Traffic-Profile-Manager/releases/latest">Release notes</a> ·
  <a href="#verify">Verify your download</a>
</p>

<p><a href="../README.md">Русский</a> · <strong>English</strong></p>

</div>

---

Traffic Profile Manager is a portable console manager for zapret2 on Windows.
It runs built-in and custom profiles, compares them on your connection and
manages game filters and the Windows service. JSON stores the strategies and
BAT launchers start the built-in profiles. No VPN and no telemetry.

Compare profiles against the endpoints you choose, inspect the results and
select a profile. Customize domains, IP ranges and exclusions; run a profile
in a visible window or install it as an automatic service. Results describe
endpoint reachability during that particular run and depend on your connection.

Version 1.4.0 includes 15 profiles, YouTube playback checks in the profile
comparison and `winws2` v1.0.8. [Changelog](CHANGELOG.md).

## 🎬 See the workflow

![Manager menu, game filters, Base session, status, domain packs and named setups](media/manager-demo.gif)

[About the demo](media/README.md).

## 🚀 Quick start

1. Download `TrafficProfileManager.zip` from the latest release above.
2. Extract the entire `TrafficProfileManager` folder before running anything.
3. Open `Manager.bat` and approve the Windows administrator prompt.
4. Select **Run a profile in a visible window**, then try **Base**.
5. Keep the profile window open. Close it or press `Ctrl+C` to stop the profile
   and clean up its temporary mappings.

Run one profile at a time. To switch from the automatic service to visible
mode, choose **Remove the automatic service** in the manager.
The interface defaults to English; **Manager → Language** switches between
English and Russian and remembers your choice.

## ✨ What you can control

| Task | Where to start |
| --- | --- |
| Compare profiles on your connection | **Test and compare profiles**. The baseline, quick/full modes and YouTube playback probe produce TXT, CSV and JSON reports. |
| Adjust domains, IP/CIDR ranges and exclusions | **Edit custom target lists** and **Edit custom exclusion lists** |
| Create or edit a strategy | **Create a custom profile** offers a step-by-step constructor with `--dry-run`, or a copy you can edit as JSON. |
| Save and switch complete setups | **Named setups and application**; editable JSON/TXT and `tools\run-setup.bat <id>` |
| Inspect pending settings or apply them to a service | **Show status** or **Named setups and application** |
| Configure games and domain groups | **Game filters** and **Domain packs** |
| Use an automatic Windows service | **Install a profile as an automatic service** and **Background component controls** |
| Inspect application connectivity | **Application diagnostics** |
| Back up settings or apply an update | **Backup and restore** and **Update and rollback** |

Requires x64 Windows 10/11, Windows PowerShell 5.1 for BAT and CMD launchers,
and system `curl.exe` for HTTP comparisons. The playback probe uses an
installed copy of Microsoft Edge or Google Chrome.
The release ZIP includes the runtime. Source checkouts require the pinned
upstream runtime described in [the build guide](CONTRIBUTING.md#проверки-и-сборка).
The application uses BAT, CMD and PowerShell entry points.

<a id="verify"></a>

Named setups are stored under `state/setups` and included in user backups. They
reference profile, domain-pack and game-filter IDs, transport settings and their
own TXT target/exclusion lists. Language and runtime location remain independent.
Switch with stopped profiles; applying settings to an installed service validates
the candidate and restores the previous configuration if activation fails.
Comparison settings are editable in `config/benchmark.json`. The score uses the
best round for each profile. The YouTube probe uses Edge or Chrome and checks
that the video advances at least two seconds. [Detailed workflow](SETUPS.md).

## 🔐 Administrator access and download verification

WinDivert intercepts and modifies network packets, so running a profile requires
administrator access. `Manager.bat` requests elevation when opened. Read-only CLI
commands, diagnostics and `winws2 --dry-run` can run without elevation. A service
is installed only when you choose that action; temporary mappings affect the
marked Traffic Profile Manager block in Windows `hosts`.

Download both `TrafficProfileManager.zip` and `SHA256SUMS.txt` from the same
[official release](https://github.com/ArcheKaren/Traffic-Profile-Manager/releases/latest).
In the download folder, run:

```powershell
Get-FileHash -LiteralPath .\TrafficProfileManager.zip -Algorithm SHA256
Get-Content -LiteralPath .\SHA256SUMS.txt
```

The 64-character hashes must match. A checksum confirms file integrity; it does
not by itself prove that software is safe. WinDivert may trigger antivirus
warnings. Inspect the source, provenance and warning details before deciding
whether to run the program.

[Project source](https://github.com/ArcheKaren/Traffic-Profile-Manager) ·
[CI checks and release builds](https://github.com/ArcheKaren/Traffic-Profile-Manager/actions) ·
[Runtime provenance](../runtime/SOURCE.json) ·
[Detailed verification guide in Russian](VERIFY.md)

Reports and logs stay on your computer. The application has no analytics or
telemetry. Network operations include your chosen diagnostic/comparison targets,
DNS resolution for configured temporary mappings and explicit update checks.

## 📚 Documentation and license

The [full Russian manual](../README.md) covers profiles, command-line usage,
service operation and cleanup. See [contributing](CONTRIBUTING.md) and
[security reporting](SECURITY.md) for development and vulnerability reports.

Project code and documentation use the [MIT license](LICENSE). Bundled upstream
components have their own licenses, listed in [third-party notices](THIRD-PARTY-LICENSES.txt).
