Copies of device-lock.sh and _lib.sh at 08a4ab7, the last version before the host claim moved to its
own file at the state root (#626). device-lock-gaps.bats runs them beside the current script, to
check that an older plugin copy in the claimant's repo still reads a live host claim as a live
holder. Stored as .txt so they are not linted, measured or shipped as scripts.
