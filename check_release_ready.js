const { execSync } = require('child_process');

// Guards against `npm run release:*` leaving a stray local commit/tag behind
// when it can't push: run before increment_version.js so no state has been
// mutated yet if a check fails.

function run(cmd) {
    return execSync(cmd, { encoding: 'utf8' }).trim();
}

// A fork releases from its own branch and remote: RELEASE_BRANCH and RELEASE_REMOTE
const releaseBranch = process.env.RELEASE_BRANCH || 'main';
const releaseRemote = process.env.RELEASE_REMOTE || 'origin';

function fail(message) {
    console.error(`Error: ${message}`);
    process.exit(1);
}

const branch = run('git rev-parse --abbrev-ref HEAD');
if (branch !== releaseBranch) {
    fail(`releases must be run from '${releaseBranch}' (currently on '${branch}'). Set RELEASE_BRANCH to release from another branch.`);
}

const status = run('git status --porcelain');
if (status) {
    fail("working tree is not clean. Commit or stash your changes before releasing.");
}

try {
    run(`git fetch ${releaseRemote} ${releaseBranch} --quiet`);
} catch (e) {
    fail(`could not fetch '${releaseRemote}/${releaseBranch}': ${e.message}`);
}

try {
    run(`git merge-base --is-ancestor ${releaseRemote}/${releaseBranch} ${releaseBranch}`);
} catch (e) {
    fail(`local '${releaseBranch}' is behind (or has diverged from) '${releaseRemote}/${releaseBranch}'. Pull/rebase before releasing.`);
}

console.log(`✓ Release preflight checks passed (on ${releaseBranch}, clean tree, not behind ${releaseRemote}).`);
