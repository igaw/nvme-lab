"""'lab parity': the CI-parity runs of an nvme-cli tree before a push.

Each job gets its own tree, NAME-JOB in the scratch directory of the CI
host, because scripts/build.sh owns the .build-ci of its tree. The trees
are synced, then the jobs run in parallel in nvme-cli's CI images, each
logging to LOGDIR/JOB.log. The trees stay, so the next run is
incremental; --rm removes them, or 'lab scratch HOST --rm'.

Jobs (the set 'master', for nvme-cli master):
  deb   debian, gcc release
  tw    tumbleweed, gcc release
  muon  debian, muon
  val   debian, clang release under valgrind (-x); valgrind refuses
        docker's huge fd limit, hence the ulimit

The maintenance branches have their own sets, the jobs of their CI
workflows: --set cli-2.x (nvme-cli 2.x) and --set libnvme-1.x. --list
shows the jobs of every set.
"""

import os
import re
import subprocess
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass
from pathlib import Path

from . import ci, remote, sync
from .config import ConfigError


@dataclass(frozen=True)
class Job:
    name: str
    image: str
    command: str
    # docker's network; the default one has no DNS on the CI host, jobs
    # that download a subproject need 'host'
    network: str | None = None


JOBS = (
    Job('deb', 'debian', 'scripts/build.sh -b release -c gcc'),
    Job('tw', 'tumbleweed', 'scripts/build.sh -b release -c gcc'),
    Job('muon', 'debian', 'scripts/build.sh -m muon'),
    Job('val', 'debian',
        'ulimit -n 4096 && scripts/build.sh -b release -c clang -x'),
)


def _host(name, image, command):
    return Job(name, image, command, network='host')


# What the workflows of both maintenance branches run
_MAINTENANCE = (
    *(_host(f'{cc}-{kind}', 'debian',
            f'ulimit -n 4096 && scripts/build.sh -b {kind} -c {cc} -x')
      for cc in ('gcc', 'clang') for kind in ('debug', 'release')),
    *(_host(arch, f'ubuntu-cross-{arch}',
            f'scripts/build.sh -b release -c gcc -t {arch} cross')
      for arch in ('armhf', 's390x', 'ppc64le')),
    _host('fallback', 'debian', 'scripts/build.sh -b release -c gcc fallback'),
    _host('muon', 'debian', 'scripts/build.sh -m muon'),
    _host('docs', 'debian', 'scripts/build.sh docs'),
)

SETS = {
    'master': JOBS,
    'cli-2.x': _MAINTENANCE + (
        _host('make-static', 'debian', 'make static'),
        _host('static', 'debian', 'scripts/build.sh static'),
        _host('distro', 'debian', 'scripts/build.sh distro'),
    ),
    'libnvme-1.x': _MAINTENANCE + (
        _host('libdbus', 'debian',
              'scripts/build.sh -b release -c gcc libdbus'),
    ),
}

# How many jobs run at a time (16 CPUs, 15 GB)
PARALLEL = 4

MESON_RE = re.compile(r'^(Ok|Expected Fail|Fail|Unexpected Pass|Skipped|'
                      r'Timeout):\s+(\d+)', re.M)
MUON_RE = re.compile(r'^finished (\d+) tests, (.*)$', re.M)


def select(only=None, job_set='master'):
    """The jobs of @job_set named in @only (all if empty), in table
    order."""
    table = SETS[job_set]
    if not only:
        return list(table)
    names = {j.name for j in table}
    unknown = [n for n in only if n not in names]
    if unknown:
        raise ConfigError(f"unknown job '{unknown[0]}' (jobs: "
                          f"{', '.join(j.name for j in table)})")
    return [j for j in table if j.name in only]


def tree_name(name, job):
    return sync.check_name(f'{name}-{job.name}')


def default_log_dir(name, env=os.environ):
    cache = env.get('XDG_CACHE_HOME') or str(Path.home() / '.cache')
    return Path(cache) / 'nvme-lab' / 'parity' / sync.check_name(name)


def summarize(log):
    """The test summary of a build.sh log, as one line, or None."""
    counts = MESON_RE.findall(log)
    if counts:
        # The last summary is the one of the whole run.
        last = {}
        for key, n in counts:
            last[key] = n
        return ', '.join(f'{n} {key.lower()}' for key, n in last.items()
                         if key in ('Ok', 'Fail') or n != '0')
    m = MUON_RE.findall(log)
    if m:
        total, rest = m[-1]
        return f'{total} tests, {rest}'
    return None


def job_argv(cfg, host, name, job):
    return ci.ci_argv(cfg, host, job.image,
                      sync.scratch_dir(tree_name(name, job)), job.command,
                      network=job.network)


def run(cfg, host, name, jobs, log_dir, tree='.', ref='HEAD',
        worktree=False, pull=False, parallel=PARALLEL, rm=False, log=print):
    """Sync, run @jobs, @parallel at a time, and report each when it is
    done. Returns 0 if all passed."""
    for job in jobs:
        sync.sync(cfg, host, tree=tree, name=tree_name(name, job), ref=ref,
                  worktree=worktree, log=log)

    if pull:
        for image in dict.fromkeys(j.image for j in jobs):
            log(f'pulling {ci.image_ref(image)}')
            remote.run(cfg, host, ['docker', 'pull', '-q',
                                   ci.image_ref(image)],
                       check=True, stdout=subprocess.DEVNULL)

    log_dir = Path(log_dir)
    log_dir.mkdir(parents=True, exist_ok=True)

    def run_job(job):
        path = log_dir / f'{job.name}.log'
        with open(path, 'w', encoding='utf-8') as f:
            rc = subprocess.run(job_argv(cfg, host, name, job),
                                stdin=subprocess.DEVNULL, stdout=f,
                                stderr=subprocess.STDOUT).returncode
        return rc, path

    log(f'running {", ".join(j.name for j in jobs)}; logs in {log_dir}')
    width = max(5, *(len(j.name) for j in jobs))
    failed = False
    with ThreadPoolExecutor(parallel) as pool:
        futures = {pool.submit(run_job, job): job for job in jobs}
        try:
            for future in as_completed(futures):
                rc, path = future.result()
                text = path.read_text(encoding='utf-8', errors='replace')
                verdict = 'PASS' if rc == 0 else f'FAIL (exit {rc})'
                failed |= rc != 0
                log(f'{futures[future].name:<{width}} {verdict:<14} '
                    f'{summarize(text) or "no summary"}  {path}')
        except BaseException:
            # Ctrl-C: don't start the jobs that wait
            pool.shutdown(wait=False, cancel_futures=True)
            raise

    if rm:
        remote.run(cfg, host, ['rm', '-rf', '--', *(
            sync.scratch_dir(tree_name(name, job)) for job in jobs)],
            check=True)

    return 1 if failed else 0
