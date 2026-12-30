# Changelog

All notable changes to this project will be documented in this file.
Format based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/), following [Semantic Versioning](https://semver.org/).

## [1.1.1] - 2026-12-30
### Changed
- Changed debug toggle parameter from `ReclaimHW_Debug` to global C-Bus UserParam `Debug` (`0/250/65535`).

## [1.1.0] - 2026-12-30
### Fixed
- Fixed `ParsePayload` Modbus register extraction: Reclaim status payloads return `modbusVal` as an interleaved `[reg, val, reg, val, ...]` array rather than a contiguous zero-indexed array.
- Fixed `deriveHexId`: Reclaim 17-digit decimal unit IDs convert to 14 hex characters (12-char MAC + 2-char checksum); added arbitrary-precision decimal-to-hex conversion for 32-bit Lua engines and trimmed the checksum so the MQTT topic correctly subscribes to `dontek<mac>/status/psw`.
- Fixed `CBUS_NETWORK` parameter: Defaulted to local network `0` with string conversion for `SetUserParam`.
- Added automatic initial QoS 1 read publish on MQTT connect.

## [1.0.0] - 2025-01-01
### Added
- Initial release of Reclaim Energy Hot Water C-Bus LogicMachine integration.
- `user_library_reclaim.lua` and `script_resident_poll.lua`.
