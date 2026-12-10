Copies of device-lock.sh and _lib.sh at 33fffac, the last version before per-device locks (#563).
device-lock-gaps.bats runs them beside the current script, to check that an older plugin copy still
reads a live device lock as a live holder. Stored as .txt so they are not linted, measured or shipped
as scripts.
