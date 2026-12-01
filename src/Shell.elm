module Shell exposing
    ( checkDiffScript
    , compileScript
    , ecoProbeScript
    , extractScript
    , readSecretScript
    , rollbackScript
    , run
    , runSh
    , saveProviderScript
    , spawnSupervisor
    , syncGoodScript
    )

{-| Single ChildProcess adapter and all POSIX shell scripts for econaught. -}

import Bytes exposing (Bytes)
import Bytes.Decode as BD
import ChildProcess
import Task
import Types exposing (ShResult)


shOpts : ChildProcess.RunOptions
shOpts =
    let
        base =
            ChildProcess.defaultRunOptions
    in
    { base | shell = ChildProcess.NoShell, runDuration = ChildProcess.Milliseconds 600000 }


run : String -> List String -> (ShResult -> msg) -> Cmd msg
run script args toMsg =
    runSh script args |> Task.attempt (toResult >> toMsg)


runSh : String -> List String -> Task.Task ChildProcess.FailedRun { stdout : Bytes, stderr : Bytes }
runSh script args =
    ChildProcess.run "/bin/sh" ("-c" :: script :: "_" :: args) shOpts


toResult : Result ChildProcess.FailedRun { stdout : Bytes, stderr : Bytes } -> ShResult
toResult res =
    case res of
        Ok o ->
            { ok = True, code = 0, out = combine o.stdout o.stderr, spawnErr = False }

        Err (ChildProcess.ProgramError pe) ->
            { ok = False, code = pe.exitCode, out = combine pe.stdout pe.stderr, spawnErr = False }

        Err (ChildProcess.InitError _) ->
            { ok = False, code = 127, out = "Failed to spawn /bin/sh", spawnErr = True }


spawnSupervisor : String -> List String -> msg -> (Int -> msg) -> Cmd msg
spawnSupervisor selfBin userArgs noopMsg exitMsg =
    let
        opts =
            ChildProcess.defaultSpawnOptions (ChildProcess.Integrated (\_ -> noopMsg)) exitMsg
    in
    ChildProcess.spawn "/bin/sh" ("-c" :: superviseScript :: "_" :: selfBin :: userArgs) { opts | shell = ChildProcess.NoShell }


combine : Bytes -> Bytes -> String
combine out err =
    let
        ( a, b ) =
            ( decode out, decode err )
    in
    if String.isEmpty b then
        a

    else if String.isEmpty a then
        b

    else if String.endsWith "\n" a then
        a ++ b

    else
        a ++ "\n" ++ b


decode : Bytes -> String
decode b =
    BD.decode (BD.string (Bytes.width b)) b |> Maybe.withDefault ""


superviseScript : String
superviseScript =
    """bin="${ECONAUGHT_BIN:-$1}"; shift
resumed=0; swapped=0
trap : INT
while :; do
  if [ "$resumed" -eq 1 ]; then "$bin" --worker --resumed "$@"; else "$bin" --worker "$@"; fi
  code=$?
  if [ "$code" -eq 42 ]; then
    cp "$bin" "$bin.prev.tmp" && mv "$bin.prev.tmp" "$bin.prev" && mv "$bin.next" "$bin" || { echo "econaught supervisor: swap failed" >&2; exit 1; }
    resumed=1; swapped=1
  elif [ "$swapped" -eq 1 ] && [ "$code" -ne 0 ] && [ "$code" -ne 10 ] && [ "$code" -ne 130 ] && [ "$code" -ne 143 ]; then
    swapped=0
    cp "$bin.prev" "$bin.rollback.tmp" && mv "$bin.rollback.tmp" "$bin" || { echo "econaught supervisor: rollback failed" >&2; exit 1; }
    echo "[supervisor: rolled back crashed binary]" >&2
  else
    exit "$code"
  fi
done"""


ecoFn : String
ecoFn =
    """resolve_eco() {
  tried=''
  for cand in "${ECO:-}" "$(command -v eco 2>/dev/null || true)" $(ls -1d "$HOME"/.local/eco-*/bin/eco 2>/dev/null | sort -r || true) /usr/local/bin/eco /opt/homebrew/bin/eco; do
    [ -n "$cand" ] || continue
    [ -x "$cand" ] || { tried="$tried $cand(not-exec)"; continue; }
    real="$cand"
    if command -v readlink >/dev/null 2>&1; then r2="$(readlink -f "$cand" 2>/dev/null || true)"; [ -n "$r2" ] && real="$r2"; fi
    prefix="$(dirname "$(dirname "$real")")"
    if [ -n "${ECO_HOME:-}" ]; then eh="$ECO_HOME"; elif [ -d "$prefix/home" ]; then eh="$prefix/home"; else eh="$HOME"; fi
    if HOME="$eh" "$cand" --version >/dev/null 2>&1; then ECO_FOUND="$cand"; ECO_HOME_FOUND="$eh"; return 0; fi
    tried="$tried $cand(probe-failed)"
  done
  echo "No working eco compiler found. Tried:${tried:- (none)}. Set ECO/ECO_HOME or install eco." >&2
  return 126
}"""


ecoProbeScript : String
ecoProbeScript =
    ecoFn ++ "\nif resolve_eco 2>/dev/null; then printf '%s (ECO_HOME=%s)' \"$ECO_FOUND\" \"$ECO_HOME_FOUND\"; else printf 'not found'; fi"


compileScript : String
compileScript =
    ecoFn
        ++ """
root="$1"; out="$2"
resolve_eco || exit 126
cd "$root" || exit 1
b64="$(tar -czf - --exclude='src/SelfSource.elm' elm.json src/*.elm | base64 | tr -d '\\r\\n')"
printf 'module SelfSource exposing (tarGzBase64)\\n\\ntarGzBase64 : String\\ntarGzBase64 =\\n    "%s"\\n' "$b64" > src/SelfSource.elm
rm -f "$out"
HOME="$ECO_HOME_FOUND" "$ECO_FOUND" make src/Main.elm --output="$out" """


extractScript : String
extractScript =
    """dir="$1"; b64="$2"
mkdir -p "$dir"
(printf '%s' "$b64" | base64 -d 2>/dev/null || printf '%s' "$b64" | base64 -D) | tar -xzf - -C "$dir"
good="$dir/.econaught/good"
if [ ! -d "$good/src" ]; then
  mkdir -p "$good/src" && cp "$dir"/src/*.elm "$good/src/" && cp "$dir/elm.json" "$good/elm.json"
fi"""


syncGoodScript : Bool -> String
syncGoodScript overwrite =
    let
        guard =
            if overwrite then
                "rm -rf \"$good\" && "

            else
                "[ -d \"$good/src\" ] && [ -f \"$good/elm.json\" ] && exit 0; "
    in
    "root=\"$1\"; good=\"$2\"; [ -d \"$root/src\" ] && [ -f \"$root/elm.json\" ] || exit 0; "
        ++ guard
        ++ "mkdir -p \"$good/src\" && cp \"$root\"/src/*.elm \"$good/src/\" && rm -f \"$good/src/SelfSource.elm\" && cp \"$root/elm.json\" \"$good/elm.json\""


checkDiffScript : String
checkDiffScript =
    """root="$1"; good="$2"
[ -d "$root/src" ] && [ -d "$good/src" ] || exit 0
diff -rq -x SelfSource.elm "$good/src" "$root/src" >/dev/null 2>&1
[ "$?" -eq 1 ] && exit 1
if [ -f "$good/elm.json" ] && [ -f "$root/elm.json" ]; then
  diff -q "$good/elm.json" "$root/elm.json" >/dev/null 2>&1
  [ "$?" -eq 1 ] && exit 1
fi
exit 0"""


rollbackScript : String
rollbackScript =
    """root="$1"; good="$2"; broken="$3"
[ -d "$good/src" ] || exit 0
rm -rf "$broken" && mkdir -p "$broken/src"
cp "$root"/src/*.elm "$broken/src/" 2>/dev/null || true
rm -f "$broken/src/SelfSource.elm"
cp "$root/elm.json" "$broken/elm.json" 2>/dev/null || true
rm -f "$root"/src/*.elm && cp "$good"/src/*.elm "$root/src/"
[ -f "$good/elm.json" ] && cp "$good/elm.json" "$root/elm.json" || true"""


saveProviderScript : String
saveProviderScript =
    """dir="$1"; content="$2"
mkdir -p "$dir" && tmp="$dir/provider.json.new" && umask 077 && printf '%s\\n' "$content" > "$tmp" && chmod 600 "$tmp" && mv "$tmp" "$dir/provider.json" """


readSecretScript : String
readSecretScript =
    """stty -echo < /dev/tty 2>/dev/null; trap 'stty echo < /dev/tty 2>/dev/null' EXIT INT TERM; IFS= read -r val < /dev/tty; printf '%s' "$val" """
