module Main exposing (main)

{-| Minimalist, self-extracting, self-upgrading pure-Elm agent harness. -}

import Bytes exposing (Bytes)
import Bytes.Decode as BD
import Bytes.Encode as BE
import Dict exposing (Dict)
import FileSystem
import Json.Decode as D
import Json.Encode as E
import Path
import Provider
import SelfSource
import Shell
import Stream
import System
import Task exposing (Task)
import Terminal
import Types exposing (App, BootData, ChatMsg, Config, Conv, Msg(..), Phase(..), SavedProvider(..), SetupChoice(..), SetupStep(..), ShResult, ShStep(..))


type Model
    = Supervising
    | Extracting System.Environment
    | Booting
    | Running App


snapshotFormat : String
snapshotFormat =
    "econaught-persist-3"


main : Platform.Program System.Environment Model Msg
main =
    System.program { init = init, update = update, subscriptions = \_ -> Sub.none }


init : System.Environment -> ( Model, Cmd Msg )
init env =
    case List.drop 1 env.args of
        "--extract-source" :: dir :: _ ->
            ( Extracting env, Shell.run Shell.extractScript [ dir, SelfSource.tarGzBase64 ] (GotSh (ShExtract dir)) )

        "--worker" :: workerArgs ->
            ( Booting, bootTask env workerArgs )

        userArgs ->
            ( Supervising, Shell.spawnSupervisor (defaultSelfBin env) userArgs NoOp Exit )


defaultSelfBin : System.Environment -> String
defaultSelfBin env =
    let
        appPath =
            Path.toPosixString env.applicationPath
    in
    if not (String.isEmpty appPath) then
        appPath

    else
        List.head env.args |> Maybe.withDefault "econaught"



-- BOOT & PERSISTENCE


bootTask : System.Environment -> List String -> Cmd Msg
bootTask env workerArgs =
    Task.map3 (\vars cwd isTty -> ( vars, Path.toPosixString cwd, isTty ))
        System.environmentVariables
        FileSystem.currentWorkingDirectory
        (Terminal.isTerminal Terminal.Stdout)
        |> Task.andThen
            (\( vars, cwd, isTty ) ->
                let
                    selfBin =
                        Provider.nonEmptyEnv "ECONAUGHT_BIN" vars |> Maybe.withDefault (defaultSelfBin env)

                    dataDir =
                        Provider.nonEmptyEnv "ECONAUGHT_DATA_DIR" vars |> Maybe.withDefault (cwd ++ "/.econaught")

                    codexHome =
                        Dict.get "CODEX_HOME" vars |> Maybe.withDefault ((Dict.get "HOME" vars |> Maybe.withDefault ".") ++ "/.codex")
                in
                Task.map4
                    (\rootDir codexAuth savedProv snap ->
                        BootReady
                            { env = env
                            , args = workerArgs
                            , envVars = vars
                            , cwd = cwd
                            , rootDir = rootDir
                            , selfBin = selfBin
                            , codexAuthRaw = codexAuth
                            , savedProviderRaw = savedProv
                            , snapshotRaw = snap
                            , isTty = isTty
                            }
                    )
                    (resolveRootDir vars cwd selfBin dataDir)
                    (readTextMaybe (codexHome ++ "/auth.json"))
                    (readTextMaybe (dataDir ++ "/provider.json"))
                    (readTextMaybe (dataDir ++ "/snapshot"))
            )
        |> Task.perform identity


resolveRootDir : Dict String String -> String -> String -> String -> Task Never String
resolveRootDir vars cwd selfBin dataDir =
    case Provider.nonEmptyEnv "ECONAUGHT_ROOT" vars of
        Just r ->
            Task.succeed r

        Nothing ->
            let
                parentOfBin =
                    dirname (dirname selfBin)

                checkCwd =
                    fileExists (cwd ++ "/src/Main.elm")
                        |> Task.map (\ok -> if ok then cwd else dataDir ++ "/source")
            in
            if String.isEmpty parentOfBin then
                checkCwd

            else
                fileExists (parentOfBin ++ "/src/Main.elm")
                    |> Task.andThen (\ok -> if ok then Task.succeed parentOfBin else checkCwd)


fileExists : String -> Task Never Bool
fileExists pathStr =
    FileSystem.metadata { resolveLink = True } (Path.fromPosixString pathStr)
        |> Task.map (always True)
        |> Task.onError (\_ -> Task.succeed False)


dirname : String -> String
dirname pathStr =
    case List.reverse (String.split "/" pathStr) of
        _ :: restRev ->
            let
                j =
                    String.join "/" (List.reverse restRev)
            in
            if String.isEmpty j && String.startsWith "/" pathStr then "/" else j

        [] ->
            ""


readTextMaybe : String -> Task Never (Maybe String)
readTextMaybe pathStr =
    FileSystem.readFile (Path.fromPosixString pathStr)
        |> Task.map (\b -> BD.decode (BD.string (Bytes.width b)) b)
        |> Task.onError (\_ -> Task.succeed Nothing)


encodeConv : Conv -> String
encodeConv c =
    E.encode 0
        (E.list identity
            [ E.string snapshotFormat
            , E.int 1
            , E.object [ ( "resumeAfterSwap", E.bool c.resumeAfterSwap ), ( "messages", E.list Provider.encodeChatMsg c.messages ) ]
            ]
        )


decodeConv : String -> Maybe Conv
decodeConv raw =
    let
        convDec =
            D.map2 (\r ms -> { messages = ms, resumeAfterSwap = r })
                (D.field "resumeAfterSwap" D.bool)
                (D.field "messages" (D.list Provider.decodeChatMsg))

        dec =
            D.map3 (\fmt ver c -> if fmt == snapshotFormat && ver == 1 then Just c else Nothing)
                (D.index 0 D.string)
                (D.index 1 D.int)
                (D.index 2 convDec)
    in
    D.decodeString dec (String.trim raw) |> Result.toMaybe |> Maybe.andThen identity


writeAtomicTask : String -> String -> String -> Task FileSystem.Error Path.Path
writeAtomicTask dir name content =
    let
        tmpPath =
            Path.fromPosixString (dir ++ "/" ++ name ++ ".new")

        finalPath =
            Path.fromPosixString (dir ++ "/" ++ name)
    in
    FileSystem.makeDirectory { recursive = True } (Path.fromPosixString dir)
        |> Task.andThen (\_ -> FileSystem.writeFileWith { createNew = False, sync = True } (BE.encode (BE.string content)) tmpPath)
        |> Task.andThen (\_ -> FileSystem.move finalPath tmpPath)


saveSnapshotCmd : String -> Maybe String -> String -> Cmd Msg
saveSnapshotCmd dir maybeCorrupt content =
    let
        task =
            case maybeCorrupt of
                Just raw ->
                    writeAtomicTask dir "snapshot-unreadable" raw
                        |> Task.onError (\_ -> Task.succeed (Path.fromPosixString dir))
                        |> Task.andThen (\_ -> writeAtomicTask dir "snapshot" content)

                Nothing ->
                    writeAtomicTask dir "snapshot" content
    in
    task |> Task.attempt (Result.map (always ()) >> Result.mapError FileSystem.errorToString >> Saved content)


checkpoint : ( App, Cmd Msg, Maybe Int ) -> ( Model, Cmd Msg )
checkpoint ( app, cmd, reqExit ) =
    let
        encoded =
            encodeConv app.conv

        wantExit =
            case reqExit of
                Just c ->
                    Just c

                Nothing ->
                    app.pendingExit

        changed =
            encoded /= app.pendingJson

        ( saveCmd, nextSaving, nextDirty ) =
            if changed then
                if app.saving then
                    ( Cmd.none, True, True )

                else
                    ( saveSnapshotCmd app.cfg.dataDir Nothing encoded, True, False )

            else
                ( Cmd.none, app.saving, app.dirty )

        exitCmd =
            case ( wantExit, nextSaving ) of
                ( Just code, False ) ->
                    System.exitWithCode code

                _ ->
                    Cmd.none
    in
    ( Running { app | pendingJson = encoded, saving = nextSaving, dirty = nextDirty, pendingExit = wantExit }
    , Cmd.batch [ saveCmd, cmd, exitCmd ]
    )



-- UPDATE


update : Msg -> Model -> ( Model, Cmd Msg )
update msg model =
    case ( msg, model ) of
        ( Exit code, _ ) ->
            ( model, System.exitWithCode code )

        ( NoOp, _ ) ->
            ( model, Cmd.none )

        ( GotSh (ShExtract dir) res, Extracting env ) ->
            let
                ( line, stream, code ) =
                    if res.ok then
                        ( "Extracted econaught source to " ++ dir, env.stdout, 0 )

                    else
                        ( "econaught: extract failed: " ++ res.out, env.stderr, 1 )
            in
            ( model, Stream.logLine line stream |> Task.perform (always (Exit code)) )

        ( BootReady b, Booting ) ->
            handleBoot b

        ( Saved written res, Running app ) ->
            case res of
                Ok () ->
                    if app.dirty && app.pendingJson /= written then
                        ( Running { app | saving = True, dirty = False }, saveSnapshotCmd app.cfg.dataDir Nothing app.pendingJson )

                    else
                        case app.pendingExit of
                            Just code ->
                                ( Running { app | saving = False, dirty = False }, System.exitWithCode code )

                            Nothing ->
                                ( Running { app | saving = False, dirty = False }, Cmd.none )

                Err err ->
                    let
                        ( nextExit, exitCmd ) =
                            case app.pendingExit of
                                Just code ->
                                    if code == 42 then ( Nothing, Cmd.none ) else ( Nothing, System.exitWithCode code )

                                Nothing ->
                                    ( Nothing, Cmd.none )
                    in
                    ( Running { app | saving = False, dirty = False, pendingExit = nextExit }
                    , Cmd.batch [ Stream.logLine ("[persist error: " ++ err ++ "]") app.env.stderr |> Task.perform (always NoOp), exitCmd ]
                    )

        ( _, Running app ) ->
            checkpoint (updateApp msg app)

        _ ->
            ( model, Cmd.none )


handleBoot : BootData -> ( Model, Cmd Msg )
handleBoot b =
    let
        ( restoredConv, corruptRaw ) =
            case b.snapshotRaw of
                Nothing ->
                    ( { messages = [], resumeAfterSwap = False }, Nothing )

                Just raw ->
                    case decodeConv raw of
                        Just c ->
                            ( c, Nothing )

                        Nothing ->
                            ( { messages = [], resumeAfterSwap = False }, Just raw )

        baseCfg =
            Provider.parseCliArgs b.args b.envVars b.cwd b.rootDir b.selfBin b.codexAuthRaw

        savedProv =
            b.savedProviderRaw |> Maybe.andThen Provider.decodeSaved

        cfg =
            if baseCfg.explicitEndpoint || baseCfg.forceSetup then
                baseCfg

            else
                savedProv |> Maybe.map (\sp -> Provider.applySaved sp b.envVars b.codexAuthRaw baseCfg) |> Maybe.withDefault baseCfg

        useColor =
            case Dict.get "H_COLOR" b.envVars of
                Just "always" ->
                    True

                Just "never" ->
                    False

                _ ->
                    b.isTty && not (Dict.member "NO_COLOR" b.envVars)

        app0 =
            { env = b.env
            , cfg = cfg
            , envVars = b.envVars
            , codexAuthRaw = b.codexAuthRaw
            , isTty = b.isTty
            , useColor = useColor
            , phase = PhaseIdle
            , conv = restoredConv
            , pendingJson = ""
            , saving = True
            , dirty = False
            , pendingExit = Nothing
            }

        syncGoodCmd =
            Shell.run (Shell.syncGoodScript cfg.resumed) [ cfg.rootDir, cfg.rootDir ++ "/.econaught/good" ] (always NoOp)

        needsSetup =
            not cfg.resumed && (cfg.forceSetup || (not cfg.explicitEndpoint && savedProv == Nothing && b.isTty))

        ( app1, bootCmd ) =
            if needsSetup then
                startSetup syncGoodCmd app0

            else
                continueAfterSetup syncGoodCmd app0

        encoded =
            encodeConv app1.conv
    in
    ( Running { app1 | pendingJson = encoded }
    , Cmd.batch [ saveSnapshotCmd cfg.dataDir corruptRaw encoded, bootCmd ]
    )


updateApp : Msg -> App -> ( App, Cmd Msg, Maybe Int )
updateApp msg app =
    case msg of
        PromptReady ->
            case app.phase of
                PhaseSetup (SetupCustomKey _) ->
                    if app.isTty then
                        ( app, Shell.run Shell.readSecretScript [] (GotSh ShReadSecret), Nothing )

                    else
                        ( app, readLineCmd app.env, Nothing )

                _ ->
                    ( app, readLineCmd app.env, Nothing )

        GotLine Nothing ->
            ( { app | phase = PhaseIdle }, Cmd.none, Just 10 )

        GotLine (Just line) ->
            case app.phase of
                PhaseSetup step ->
                    handleSetup step line app

                _ ->
                    handleUserInput line app

        GotSh ShReadSecret res ->
            if res.ok then
                case app.phase of
                    PhaseSetup (SetupCustomKey info) ->
                        handleSecret info res.out app

                    _ ->
                        ( app, Cmd.none, Nothing )

            else
                ( { app | phase = PhaseIdle }, Cmd.none, Just 10 )

        GotSh ShSaveProvider res ->
            let
                warn =
                    if res.ok then
                        Cmd.none

                    else
                        say app (paint app.useColor "31" ("[warning: could not save provider.json: " ++ res.out ++ "]"))

                ( next, cmd ) =
                    continueAfterSetup warn app
            in
            ( next, cmd, Nothing )

        GotContext info ->
            if app.phase == PhaseAsking then
                ( app, Provider.sendRequest app.cfg (buildSystemPrompt app info.eco info.files) app.conv.messages GotHttp, Nothing )

            else
                ( app, Cmd.none, Nothing )

        GotHttp (Err err) ->
            returnToHuman app [ paint app.useColor "31" err ]

        GotHttp (Ok text) ->
            let
                app1 =
                    addMsg "assistant" text app

                formatted =
                    paint app.useColor "2;36" "--- econaught ---" ++ "\n" ++ text

                code =
                    extractShellCode text
            in
            if String.isEmpty (String.trim code) then
                returnToHuman app1 [ formatted ]

            else
                ( { app1 | phase = PhaseRunningShell }
                , Cmd.batch [ say app formatted, Shell.run code [] (GotSh ShUserCmd) ]
                , Nothing
                )

        GotSh ShUserCmd res ->
            let
                recorded =
                    truncateWithNotice app.cfg.outCapBytes res.out ++ "\n[exit " ++ String.fromInt res.code ++ "]"

                app1 =
                    addMsg "user" recorded app
            in
            ( { app1 | phase = PhaseSelfCompiling }
            , Cmd.batch
                [ say app (paint app.useColor "2" recorded)
                , Shell.run Shell.checkDiffScript [ app.cfg.rootDir, app.cfg.rootDir ++ "/.econaught/good" ] (GotSh ShCheckDiff)
                ]
            , Nothing
            )

        GotSh ShCheckDiff res ->
            if not res.ok && res.code == 1 then
                ( { app | phase = PhaseSelfCompiling }
                , Shell.run Shell.compileScript [ app.cfg.rootDir, app.cfg.selfBin ++ ".next" ] (GotSh ShCompile)
                , Nothing
                )

            else
                beginAsk { app | phase = PhaseIdle }

        GotSh ShCompile res ->
            if res.ok then
                let
                    conv =
                        app.conv
                in
                ( { app | phase = PhaseSelfCompiling, conv = { conv | resumeAfterSwap = True } }
                , say app (paint app.useColor "36" "[self-compiled cleanly, hot-swapping...]")
                , Just 42
                )

            else if res.code == 126 || res.spawnErr then
                let
                    notice =
                        "[eco compiler unavailable; source edits kept]\n" ++ res.out

                    ( next, cmd, _ ) =
                        beginAsk (addMsg "user" notice app)
                in
                ( next, Cmd.batch [ say app (paint app.useColor "31" notice), cmd ], Nothing )

            else
                let
                    notice =
                        "[self-modification rolled back; failed edits preserved in " ++ app.cfg.rootDir ++ "/.econaught/broken/]\n" ++ res.out

                    root =
                        app.cfg.rootDir
                in
                ( addMsg "user" notice { app | phase = PhaseIdle }
                , Cmd.batch
                    [ say app (paint app.useColor "31" notice)
                    , Shell.run Shell.rollbackScript [ root, root ++ "/.econaught/good", root ++ "/.econaught/broken" ] (GotSh ShRollback)
                    ]
                , Nothing
                )

        GotSh ShRollback _ ->
            beginAsk app

        _ ->
            ( app, Cmd.none, Nothing )



-- SETUP WIZARD & INPUT


startSetup : Cmd Msg -> App -> ( App, Cmd Msg )
startSetup extraCmd app =
    let
        choices =
            Provider.detectChoices app.envVars app.codexAuthRaw

        lines =
            "Select a provider (saved for future runs):"
                :: List.indexedMap (\i c -> "  " ++ String.fromInt (i + 1) ++ ") " ++ Provider.choiceLabel app.envVars c) choices

        prompt =
            String.join "\n" lines ++ "\nselect [1-" ++ String.fromInt (List.length choices) ++ "]: "
    in
    ( { app | phase = PhaseSetup (SetupChoose choices) }
    , Cmd.batch [ extraCmd, Stream.logString prompt app.env.stdout |> Task.perform (always PromptReady) ]
    )


handleSetup : SetupStep -> String -> App -> ( App, Cmd Msg, Maybe Int )
handleSetup step rawLine app =
    let
        trimmed =
            String.trim rawLine

        askStep next prompt =
            ( { app | phase = PhaseSetup next }, Stream.logString prompt app.env.stdout |> Task.perform (always PromptReady), Nothing )

        saveChoice sp =
            let
                nextCfg =
                    Provider.applySaved sp app.envVars app.codexAuthRaw app.cfg
            in
            ( { app | cfg = nextCfg, phase = PhaseIdle }
            , Shell.run Shell.saveProviderScript [ nextCfg.dataDir, E.encode 0 (Provider.encodeSaved sp) ] (GotSh ShSaveProvider)
            , Nothing
            )
    in
    case step of
        SetupChoose choices ->
            let
                idx =
                    if String.isEmpty trimmed then Just 1 else String.toInt trimmed
            in
            case idx |> Maybe.andThen (\n -> choices |> List.drop (n - 1) |> List.head) of
                Just ChoiceCodex ->
                    saveChoice SavedCodex

                Just ChoiceGrok ->
                    saveChoice SavedGrok

                Just ChoiceCustom ->
                    askStep SetupCustomUrl "Endpoint URL: "

                Nothing ->
                    askStep (SetupChoose choices) ("Invalid selection. Enter 1-" ++ String.fromInt (List.length choices) ++ ": ")

        SetupCustomUrl ->
            if String.isEmpty trimmed then
                askStep SetupCustomUrl "Endpoint URL cannot be empty. Endpoint URL: "

            else
                askStep (SetupCustomModel trimmed) "Model (optional, Enter for default): "

        SetupCustomModel url ->
            askStep (SetupCustomKey { url = url, model = trimmed }) "API key (hidden): "

        SetupCustomKey info ->
            handleSecret info rawLine app


handleSecret : { url : String, model : String } -> String -> App -> ( App, Cmd Msg, Maybe Int )
handleSecret info secret app =
    let
        sp =
            SavedCustom { url = info.url, key = String.trim secret, model = info.model }

        nextCfg =
            Provider.applySaved sp app.envVars app.codexAuthRaw app.cfg

        nl =
            if app.isTty then say app "" else Cmd.none
    in
    ( { app | cfg = nextCfg, phase = PhaseIdle }
    , Cmd.batch [ nl, Shell.run Shell.saveProviderScript [ nextCfg.dataDir, E.encode 0 (Provider.encodeSaved sp) ] (GotSh ShSaveProvider) ]
    , Nothing
    )


continueAfterSetup : Cmd Msg -> App -> ( App, Cmd Msg )
continueAfterSetup extraCmd app =
    case app.cfg.initialPrompt of
        Just prompt ->
            if String.isEmpty (String.trim prompt) then
                resumeAfterBoot extraCmd app

            else
                let
                    conv =
                        app.conv

                    app1 =
                        { app | conv = { messages = conv.messages ++ [ { role = "user", content = prompt } ], resumeAfterSwap = False } }

                    ( app2, askCmd, _ ) =
                        beginAsk app1
                in
                ( app2, Cmd.batch [ extraCmd, say app (formatHuman app.useColor prompt), askCmd ] )

        Nothing ->
            resumeAfterBoot extraCmd app


resumeAfterBoot : Cmd Msg -> App -> ( App, Cmd Msg )
resumeAfterBoot extraCmd app =
    if app.conv.resumeAfterSwap then
        let
            conv =
                app.conv

            ( app1, askCmd, _ ) =
                beginAsk { app | conv = { conv | resumeAfterSwap = False }, phase = PhaseIdle }
        in
        ( app1, Cmd.batch [ extraCmd, askCmd ] )

    else
        let
            ( app1, promptCmd, _ ) =
                returnToHuman app [ paint app.useColor "2" ("econaught ready (" ++ app.cfg.model ++ "). Commands: /clear, /retry, /provider") ]
        in
        ( app1, Cmd.batch [ extraCmd, promptCmd ] )


handleUserInput : String -> App -> ( App, Cmd Msg, Maybe Int )
handleUserInput rawText app =
    case String.trim rawText of
        "" ->
            returnToHuman app []

        "/clear" ->
            returnToHuman { app | conv = { messages = [], resumeAfterSwap = False } } [ paint app.useColor "2" "[conversation cleared]" ]

        "/retry" ->
            case List.reverse app.conv.messages of
                last :: _ ->
                    if last.role == "user" then
                        beginAsk app

                    else
                        returnToHuman app [ paint app.useColor "2" "[nothing to retry]" ]

                [] ->
                    returnToHuman app [ paint app.useColor "2" "[nothing to retry]" ]

        "/provider" ->
            let
                ( next, cmd ) =
                    startSetup Cmd.none app
            in
            ( next, cmd, Nothing )

        _ ->
            let
                conv =
                    app.conv

                ( next, askCmd, _ ) =
                    beginAsk { app | conv = { messages = conv.messages ++ [ { role = "user", content = rawText } ], resumeAfterSwap = False } }
            in
            ( next, Cmd.batch [ say app (formatHuman app.useColor rawText), askCmd ], Nothing )


beginAsk : App -> ( App, Cmd Msg, Maybe Int )
beginAsk app =
    let
        listSources =
            FileSystem.listDirectory (Path.fromPosixString (app.cfg.rootDir ++ "/src"))
                |> Task.map
                    (List.filter (\e -> e.entityType == FileSystem.File)
                        >> List.map (\e -> e.path.filename)
                        >> List.filter (\n -> String.endsWith ".elm" n && n /= "SelfSource.elm")
                        >> List.sort
                    )
                |> Task.onError (\_ -> Task.succeed [])

        probeEco =
            Shell.runSh Shell.ecoProbeScript []
                |> Task.map (\o -> BD.decode (BD.string (Bytes.width o.stdout)) o.stdout |> Maybe.withDefault "" |> String.trim)
                |> Task.onError (\_ -> Task.succeed "not found")
    in
    ( { app | phase = PhaseAsking }
    , Task.map2 (\files eco -> GotContext { files = files, eco = eco }) listSources probeEco |> Task.perform identity
    , Nothing
    )



-- OUTPUT, SHELL EXTRACTION & SYSTEM PROMPT


returnToHuman : App -> List String -> ( App, Cmd Msg, Maybe Int )
returnToHuman app lines =
    let
        body =
            if List.isEmpty lines then "" else String.join "\n" lines ++ "\n"

        prompt =
            if app.isTty then paint app.useColor "1;32" "you> " else ""

        out =
            body ++ prompt

        task =
            if String.isEmpty out then Task.succeed () else Stream.logString out app.env.stdout
    in
    ( { app | phase = PhaseIdle }, Task.perform (always PromptReady) task, Nothing )


readLineCmd : System.Environment -> Cmd Msg
readLineCmd env =
    Stream.readLine env.stdin
        |> Task.attempt (Result.map stripTrailingNewlines >> Result.toMaybe >> GotLine)


say : App -> String -> Cmd Msg
say app text =
    Stream.logLine text app.env.stdout |> Task.perform (always NoOp)


paint : Bool -> String -> String -> String
paint useColor code s =
    if useColor then "\u{001B}[" ++ code ++ "m" ++ s ++ "\u{001B}[0m" else s


formatHuman : Bool -> String -> String
formatHuman useColor text =
    String.split "\n" text
        |> List.map (\l -> if useColor then paint True "1;32" "▍" ++ " " ++ paint True "32" l else "> " ++ l)
        |> String.join "\n"


addMsg : String -> String -> App -> App
addMsg role content app =
    let
        c =
            app.conv
    in
    { app | conv = { c | messages = c.messages ++ [ { role = role, content = content } ] } }


buildSystemPrompt : App -> String -> List String -> String
buildSystemPrompt app eco files =
    let
        sourceLine =
            if List.isEmpty files then
                "Source: not extracted yet. To inspect or upgrade yourself, run:\n  \"" ++ app.cfg.selfBin ++ "\" --extract-source \"" ++ app.cfg.rootDir ++ "\"\n"

            else
                "Source (" ++ app.cfg.rootDir ++ "/src): " ++ String.join ", " files ++ " (read files on demand via shell).\n"

        ecoHint =
            if eco == "not found" then
                "eco compiler not found. Prebuilt v0.2.0 tarballs: https://github.com/eco-lang/eco-compiler/releases/download/v0.2.0/ (arm64-darwin / x86_64-linux-musl).\n"

            else
                ""
    in
    "You are econaught, a minimalist self-upgrading pure-Elm agent harness.\n"
        ++ "Runtime: rootDir=" ++ app.cfg.rootDir ++ ", selfBin=" ++ app.cfg.selfBin ++ ", eco=" ++ eco ++ "\n"
        ++ sourceLine
        ++ ecoHint
        ++ "To run shell commands, emit ONLY a closed fenced ```sh block (never XML/DSML tool tags like <|DSML|>). When no command is needed, respond in plain text.\n"
        ++ "Self-upgrade: editing src/*.elm or elm.json in rootDir automatically embeds the new source, compiles with eco, saves state, and hot-swaps.\n"
        ++ "Keep shared types in src/Types.elm. If a compile fails, src/ rolls back and failed edits are preserved in " ++ app.cfg.rootDir ++ "/.econaught/broken/ so you can copy and patch them instead of rewriting from scratch."


extractShellCode : String -> String
extractShellCode text =
    let
        countTicks s i =
            if String.slice i (i + 1) s == "`" then countTicks s (i + 1) else i

        go rem inFence fenceLen blocks cur =
            case rem of
                [] ->
                    blocks |> List.reverse |> List.filter (String.trim >> String.isEmpty >> not) |> String.join "\n"

                line :: rest ->
                    let
                        t =
                            String.trimLeft line

                        n =
                            countTicks t 0
                    in
                    if not inFence then
                        if n >= 3 && List.member (String.dropLeft n t |> String.trim |> String.toLower) [ "sh", "bash", "shell" ] then
                            go rest True n blocks []

                        else
                            go rest False 0 blocks []

                    else if n >= fenceLen && String.isEmpty (String.trim (String.dropLeft n t)) then
                        go rest False 0 (String.join "\n" (List.reverse cur) :: blocks) []

                    else
                        go rest True fenceLen blocks (line :: cur)
        fenced =
            go (String.split "\n" text) False 0 [] []
    in
    if String.isEmpty fenced then
        extractDsmlCommands text

    else
        fenced


extractDsmlCommands : String -> String
extractDsmlCommands raw =
    let
        norm =
            String.replace "｜" "|" raw

        closeTag =
            "</|DSML| parameter>"

        go s acc =
            case List.head (String.indexes "<|DSML| parameter" s) of
                Nothing ->
                    acc |> List.reverse |> List.filter (String.trim >> String.isEmpty >> not) |> String.join "\n"

                Just start ->
                    let
                        afterStart =
                            String.dropLeft start s
                    in
                    case List.head (String.indexes ">" afterStart) of
                        Nothing ->
                            go "" acc

                        Just gt ->
                            let
                                openTag =
                                    String.left gt afterStart

                                bodyAndRest =
                                    String.dropLeft (gt + 1) afterStart
                            in
                            case List.head (String.indexes closeTag bodyAndRest) of
                                Nothing ->
                                    go "" acc

                                Just end ->
                                    let
                                        body =
                                            String.left end bodyAndRest

                                        rest =
                                            String.dropLeft (end + String.length closeTag) bodyAndRest

                                        isCmd =
                                            String.contains "name=\"command\"" openTag || String.contains "name=\"cmd\"" openTag
                                    in
                                    go rest (if isCmd then body :: acc else acc)
    in
    go norm []


truncateWithNotice : Int -> String -> String
truncateWithNotice maxBytes text =
    if BE.getStringWidth text <= maxBytes then
        text

    else
        String.left maxBytes text ++ "\n[truncated to " ++ String.fromInt maxBytes ++ " chars]"


stripTrailingNewlines : String -> String
stripTrailingNewlines s =
    if String.endsWith "\n" s || String.endsWith "\r" s then
        stripTrailingNewlines (String.dropRight 1 s)

    else
        s
