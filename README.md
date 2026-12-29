# verify-ansible-collections

Compare the Ansible collections installed on a machine with the Git tag they were
released from.

Written after the December 2026
[Ansible Galaxy security incident](https://forum.ansible.com/t/galaxy-ansible-com-currently-down/47041),
to check local copies without relying on Galaxy. It is a single POSIX shell script
that needs only `git` and standard tools. It never modifies your files and never
contacts Galaxy.

## Usage

Download the script from a release, check that its SHA-256 is the one given in the
release notes, and read it before running it:

```shell
sh verify-ansible-collections.sh
```

It needs Git 2.17 or later and network access to the hosts of the repositories,
mostly `github.com`.

Only check what changed since a date, and trust an additional publisher:

```shell
sh verify-ansible-collections.sh --since YYYY-MM-DD --trust https://github.com/manala/
```

| Option | Effect |
|---|---|
| `--since YYYY-MM-DD` | Only check collections changed since that date |
| `--trust URL_PREFIX` | Also trust repositories under this `https://` prefix |
| `--pin NAME:VERSION=COMMIT` | Require the tag to point to this full commit |
| `--skip NAME` | Do not check this collection, for example an internal one |

### Where it searches

By default, **only** your home directory (on macOS, not `~/Library` except
`~/Library/Python`) and `/usr/share/ansible`. It does **not** search system Python
packages (`/usr/lib/python3/dist-packages`, `/usr/local/lib`, Homebrew), other
users' homes or `ANSIBLE_COLLECTIONS_PATH`. Pass those as arguments, along with the
defaults you still want: arguments replace the defaults. Directories named `.git`,
`.Trash` and `node_modules` are not searched.

## Results

| Result | Meaning |
|---|---|
| `OK` | Every installed file matches the tag of a trusted repository, except the files listed under [Limits](#limits) |
| `MISMATCH` | A file was changed or added, the collection is not the one its location says, or the tag does not point to the pinned commit |
| `REVIEW` | Could not be verified: untrusted or missing repository, unusual layout |
| `FAILED` | The comparison could not be completed |

The exit status is `0` when no difference was found. It is `1` when something needs a
review, the search was incomplete, a pin was never used or nothing was compared, and
`2` for a usage or setup error.

### What to do on `MISMATCH`

It is not proof of tampering: some publishers change files at build time, such as
release notes. Do not delete or reinstall the collection yet.

1. Stop using it and copy it elsewhere.
2. Compare it with its repository. Lines starting with `Only in upstream` are often
   normal; look at changed or added code.

   ```shell
   git clone --depth 1 --branch TAG REPOSITORY upstream
   diff -r upstream INSTALLED_DIRECTORY
   ```

3. If you cannot explain a difference, consider the machine, and every secret Ansible
   used on it, as exposed.

If the tag does not point to the commit you pinned, the upstream repository itself may
have been altered.

### Why `REVIEW` is common

A collection declares its own repository, so a malicious one could point to a
repository its author controls. Only `ansible-collections`, `ansible`, `containers`
and OpenStack are trusted by default. Many publishers use their own organization: add
those you know with `--trust`.

## Limits

`OK` means "identical to the Git tag", nothing more. The script does not detect:

- a compromised upstream repository, one transferred to another owner, or a tag moved
  before you ran it. `--pin` helps if the commit comes from a lock file or a clone
  made before the incident, not from the tag you are checking;
- changes in `MANIFEST.json` and `FILES.json`, which are generated at build time;
- malicious compiled Python in `__pycache__`: such files are counted, not verified.
  Python recreates them, so you can delete them once everything else is `OK`. Keep
  them if you are investigating;
- files missing from the installed copy, and changed file permissions;
- `ansible-core` itself, standalone roles, container images, and directories it was
  not asked to search.

## Tests

```shell
sh tests/run.sh
```

The tests build harmless tampered collections in a temporary directory and check that
each one is reported. They need access to GitHub.

## License

[MIT](LICENSE)
