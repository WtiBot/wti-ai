#!/usr/bin/env bash
# All source inputs below are synthetic and reviewed with this script.
set -euo pipefail
umask 077
export LC_ALL=C GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_ALLOW_PROTOCOL=file GIT_TERMINAL_PROMPT=0
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
cd "$scratch"
export HOME="$scratch/home" GRADLE_USER_HOME="$scratch/gradle-cache"
mkdir -m 700 "$HOME"
git init -q --object-format=sha1 --initial-branch=smoke template
cd template
printf '%s\n' 'Tower first job' > fixture.txt
printf "%s\n" "rootProject.name = 'synthetic'" > settings.gradle
printf "%s\n" "plugins { id 'java' }" > build.gradle
mkdir -p src/main/java
cat > src/main/java/Proof.java <<'JAVA'
public class Proof {
    public static void main(String[] args) {
        if (Runtime.version().feature() != 21) throw new AssertionError();
        System.out.println("synthetic-ok");
    }
}
JAVA
git add -- fixture.txt settings.gradle build.gradle src/main/java/Proof.java
[[ $(git show :fixture.txt) == 'Tower first job' ]]
tree=$(git write-tree)
[[ $tree == f2013296c2b3673781281284b3f8f789872fc3d2 ]] || { echo "Unexpected fixture tree $tree" >&2; exit 1; }
export GIT_AUTHOR_DATE='2000-01-01T00:00:00Z' GIT_COMMITTER_DATE='2000-01-01T00:00:00Z'
commit=$(git -c user.name=Fixture -c user.email=fixture@example.invalid commit-tree "$tree" -m 'Reviewed fixture')
[[ $commit == 7256ba9b47733ca7297977b388374ced146189bf ]] || { echo "Unexpected fixture commit" >&2; exit 1; }
git update-ref refs/heads/smoke "$commit"
cd ..
git clone -q --no-local --no-checkout -- template checkout
cd checkout
git checkout -q --detach "$commit"
[[ $(git rev-parse 'HEAD^{tree}') == "$tree" && -z $(git status --porcelain) ]]
if command -v gradle >/dev/null; then
    gradle --offline --no-daemon --max-workers=2 build
    classes=build/classes/java/main
    compiler=gradle-offline
else
    [[ ${1:-} == --allow-jdk-only ]] || { echo 'Preloaded Gradle is required in the runner image.' >&2; exit 1; }
    mkdir classes
    java -m jdk.compiler/com.sun.tools.javac.Main -d classes src/main/java/Proof.java
    classes=classes
    compiler=jdk-only
fi
[[ $(java -cp "$classes" Proof) == synthetic-ok ]]
printf 'PASS fixture-tree=%s checkout=%s build=%s result=synthetic-ok\n' "$tree" "$commit" "$compiler"
