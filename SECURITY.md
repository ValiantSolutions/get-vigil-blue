# Security

To report a security problem in this installer or in Vigil Blue, contact your Valiant Solutions
representative. Please do not open a public issue.

## How a download is checked

1. You compare the script's sha256 with the value Valiant Solutions sent you separately.
2. The script names one release file set by its sha256 digest.
3. That file set names every container image by its sha256 digest.

Docker refuses any download that does not match its digest, so checking the script checks
everything it installs.

## Your deploy token

The token can read Valiant Solutions container images and nothing else. The script uses it only
for `install`, keeps it in a temporary directory it deletes when it finishes, and never writes
it to `.env`. Tell Valiant Solutions if a token may have been exposed, and we will revoke it.
