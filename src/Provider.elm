module Provider exposing
    ( applySaved
    , choiceLabel
    , decodeChatMsg
    , decodeSaved
    , detectChoices
    , encodeChatMsg
    , encodeSaved
    , nonEmptyEnv
    , parseCliArgs
    , sendRequest
    )

{-| Provider configuration, saved-provider codecs, HTTP transport, and SSE/JSON parsing. -}

import Dict exposing (Dict)
import Http
import Json.Decode as D
import Json.Encode as E
import Types
    exposing
        ( ChatMsg
        , Config
        , ProviderKind(..)
        , SavedProvider(..)
        , SetupChoice(..)
        )


encodeChatMsg : ChatMsg -> E.Value
encodeChatMsg m =
    E.object [ ( "role", E.string m.role ), ( "content", E.string m.content ) ]


decodeChatMsg : D.Decoder ChatMsg
decodeChatMsg =
    D.map2 ChatMsg (D.field "role" D.string) (D.field "content" D.string)


detectKind : String -> ProviderKind
detectKind url =
    if String.contains "/backend-api/codex" url then
        CodexResponses

    else if String.contains "/v1/messages" url then
        AnthropicMessages

    else
        OpenAiChat


defaultModelForUrl : String -> String
defaultModelForUrl u =
    if String.contains "/v1/messages" u then
        "claude-sonnet-4-20250514"

    else if String.contains "/backend-api/codex" u then
        "gpt-6.1-sol"

    else if String.contains "api.x.ai" u then
        "grok-3"

    else
        "gpt-4o"


nonEmptyEnv : String -> Dict String String -> Maybe String
nonEmptyEnv key envVars =
    Dict.get key envVars |> Maybe.andThen (\v -> if String.isEmpty v then Nothing else Just v)


orElse : Maybe a -> Maybe a -> Maybe a
orElse fallback primary =
    case primary of
        Just _ ->
            primary

        Nothing ->
            fallback


grokApiKey : Dict String String -> String
grokApiKey envVars =
    nonEmptyEnv "XAI_API_KEY" envVars |> orElse (nonEmptyEnv "GROK_API_KEY" envVars) |> Maybe.withDefault ""


parseCodexAuth : Maybe String -> ( String, String )
parseCodexAuth maybeRaw =
    case maybeRaw of
        Nothing ->
            ( "", "" )

        Just raw ->
            let
                pick k =
                    D.oneOf [ D.at [ "tokens", k ] D.string, D.field k D.string, D.succeed "" ]
            in
            D.decodeString (D.map2 Tuple.pair (pick "access_token") (pick "account_id")) raw
                |> Result.withDefault ( "", "" )


detectChoices : Dict String String -> Maybe String -> List SetupChoice
detectChoices envVars codexAuthRaw =
    let
        ( tok, _ ) =
            parseCodexAuth codexAuthRaw
    in
    (if String.isEmpty tok then [] else [ ChoiceCodex ])
        ++ (if String.isEmpty (grokApiKey envVars) then [] else [ ChoiceGrok ])
        ++ [ ChoiceCustom ]


choiceLabel : Dict String String -> SetupChoice -> String
choiceLabel envVars c =
    case c of
        ChoiceCodex ->
            "Codex (detected from ~/.codex/auth.json)"

        ChoiceGrok ->
            "Grok / xAI (detected from " ++ (if nonEmptyEnv "XAI_API_KEY" envVars /= Nothing then "XAI_API_KEY" else "GROK_API_KEY") ++ ")"

        ChoiceCustom ->
            "Custom endpoint URL + API key"


parseCliArgs : List String -> Dict String String -> String -> String -> String -> Maybe String -> Config
parseCliArgs args envVars cwd rootDir selfBin codexAuthRaw =
    let
        go rem acc =
            case rem of
                [] ->
                    acc

                "--worker" :: r ->
                    go r acc

                "--resumed" :: r ->
                    go r { acc | resumed = True }

                "--setup" :: r ->
                    go r { acc | forceSetup = True }

                "--url" :: v :: r ->
                    go r { acc | cliUrl = Just v }

                "--key" :: v :: r ->
                    go r { acc | cliKey = Just v }

                "--model" :: v :: r ->
                    go r { acc | cliModel = Just v }

                other :: r ->
                    go r { acc | promptParts = acc.promptParts ++ [ other ] }

        p =
            go args { cliUrl = Nothing, cliKey = Nothing, cliModel = Nothing, resumed = False, forceSetup = False, promptParts = [] }

        explicitUrl =
            p.cliUrl |> orElse (nonEmptyEnv "H_URL" envVars)

        explicitKey =
            p.cliKey |> orElse (nonEmptyEnv "H_KEY" envVars)

        modelName =
            p.cliModel
                |> orElse (nonEmptyEnv "H_MODEL" envVars)
                |> Maybe.withDefault (explicitUrl |> Maybe.map defaultModelForUrl |> Maybe.withDefault "gpt-6.1-sol")

        url =
            explicitUrl
                |> Maybe.withDefault
                    (if String.startsWith "gpt-" modelName then
                        "https://chatgpt.com/backend-api/codex/responses"

                     else if String.startsWith "grok-" modelName then
                        "https://api.x.ai/v1/chat/completions"

                     else if String.startsWith "accounts/fireworks/" modelName then
                        "https://api.fireworks.ai/inference/v1/chat/completions"

                     else
                        "https://api.anthropic.com/v1/messages"
                    )

        ( codexTok, codexAcc ) =
            parseCodexAuth codexAuthRaw

        apiKey =
            explicitKey
                |> Maybe.withDefault
                    (if String.contains "/backend-api/codex" url then
                        codexTok

                     else if String.contains "api.x.ai" url then
                        grokApiKey envVars

                     else if String.contains "/v1/messages" url then
                        Dict.get "ANTHROPIC_API_KEY" envVars |> Maybe.withDefault ""

                     else if String.contains "fireworks.ai" url then
                        Dict.get "FIREWORKS_API_KEY" envVars |> Maybe.withDefault ""

                     else
                        Dict.get "OPENAI_API_KEY" envVars |> Maybe.withDefault ""
                    )
    in
    { url = url
    , apiKey = apiKey
    , accountId = nonEmptyEnv "H_ACCOUNT" envVars |> Maybe.withDefault codexAcc
    , model = modelName
    , dataDir = nonEmptyEnv "ECONAUGHT_DATA_DIR" envVars |> Maybe.withDefault (cwd ++ "/.econaught")
    , rootDir = rootDir
    , selfBin = selfBin
    , initialPrompt = if p.resumed || List.isEmpty p.promptParts then Nothing else Just (String.join " " p.promptParts)
    , resumed = p.resumed
    , explicitEndpoint = explicitUrl /= Nothing || explicitKey /= Nothing
    , forceSetup = p.forceSetup
    , outCapBytes = Dict.get "H_OUT_CAP" envVars |> Maybe.andThen String.toInt |> Maybe.withDefault 12000
    }


applySaved : SavedProvider -> Dict String String -> Maybe String -> Config -> Config
applySaved sp envVars codexAuthRaw cfg =
    case sp of
        SavedCodex ->
            let
                ( tok, acc ) =
                    parseCodexAuth codexAuthRaw
            in
            { cfg | url = "https://chatgpt.com/backend-api/codex/responses", apiKey = tok, accountId = nonEmptyEnv "H_ACCOUNT" envVars |> Maybe.withDefault acc, model = nonEmptyEnv "H_MODEL" envVars |> Maybe.withDefault "gpt-6.1-sol" }

        SavedGrok ->
            { cfg | url = "https://api.x.ai/v1/chat/completions", apiKey = grokApiKey envVars, accountId = "", model = nonEmptyEnv "H_MODEL" envVars |> Maybe.withDefault "grok-3" }

        SavedCustom c ->
            { cfg | url = c.url, apiKey = c.key, accountId = "", model = if String.isEmpty c.model then defaultModelForUrl c.url else c.model }


encodeSaved : SavedProvider -> E.Value
encodeSaved sp =
    case sp of
        SavedCodex ->
            E.object [ ( "kind", E.string "codex" ) ]

        SavedGrok ->
            E.object [ ( "kind", E.string "grok" ) ]

        SavedCustom c ->
            E.object [ ( "kind", E.string "custom" ), ( "url", E.string c.url ), ( "key", E.string c.key ), ( "model", E.string c.model ) ]


decodeSaved : String -> Maybe SavedProvider
decodeSaved raw =
    D.field "kind" D.string
        |> D.andThen
            (\k ->
                case k of
                    "codex" ->
                        D.succeed SavedCodex

                    "grok" ->
                        D.succeed SavedGrok

                    "custom" ->
                        D.map3 (\u key m -> SavedCustom { url = u, key = key, model = m })
                            (D.field "url" D.string)
                            (D.field "key" D.string)
                            (D.oneOf [ D.field "model" D.string, D.succeed "" ])

                    _ ->
                        D.fail "unknown kind"
            )
        |> (\dec -> D.decodeString dec (String.trim raw) |> Result.toMaybe)



-- HTTP & RESPONSE PARSING


sendRequest : Config -> String -> List ChatMsg -> (Result String String -> msg) -> Cmd msg
sendRequest cfg sysPrompt messages toMsg =
    let
        kind =
            detectKind cfg.url

        optHdr name val =
            if String.isEmpty val then [] else [ Http.header name val ]

        bearer =
            if String.isEmpty cfg.apiKey then "" else "Bearer " ++ cfg.apiKey

        headers =
            case kind of
                CodexResponses ->
                    [ Http.header "Accept" "text/event-stream", Http.header "originator" "econaught" ]
                        ++ optHdr "Authorization" bearer
                        ++ optHdr "ChatGPT-Account-ID" cfg.accountId

                AnthropicMessages ->
                    Http.header "anthropic-version" "2023-06-01" :: optHdr "x-api-key" cfg.apiKey

                OpenAiChat ->
                    optHdr "Authorization" bearer

        codexMsg m =
            E.object
                [ ( "role", E.string m.role )
                , ( "content", E.list identity [ E.object [ ( "type", E.string (if m.role == "assistant" then "output_text" else "input_text") ), ( "text", E.string m.content ) ] ] )
                ]

        body =
            case kind of
                CodexResponses ->
                    E.object [ ( "model", E.string cfg.model ), ( "stream", E.bool True ), ( "store", E.bool False ), ( "instructions", E.string sysPrompt ), ( "input", E.list codexMsg messages ) ]

                AnthropicMessages ->
                    E.object [ ( "model", E.string cfg.model ), ( "stream", E.bool True ), ( "max_tokens", E.int 32000 ), ( "system", E.string sysPrompt ), ( "messages", E.list encodeChatMsg messages ) ]

                OpenAiChat ->
                    E.object [ ( "model", E.string cfg.model ), ( "stream", E.bool True ), ( "max_tokens", E.int 32000 ), ( "messages", E.list encodeChatMsg ({ role = "system", content = sysPrompt } :: messages) ) ]
    in
    Http.request
        { method = "POST"
        , headers = headers
        , url = cfg.url
        , body = Http.jsonBody body
        , expect =
            Http.expectStringResponse toMsg
                (\resp ->
                    case resp of
                        Http.GoodStatus_ _ raw ->
                            parseResponse kind raw

                        Http.BadStatus_ meta b ->
                            Err ("API error HTTP " ++ String.fromInt meta.statusCode ++ ": " ++ String.left 400 b)

                        Http.BadUrl_ u ->
                            Err ("HTTP error: Bad URL: " ++ u ++ " (use /retry to resend)")

                        Http.Timeout_ ->
                            Err "HTTP error: request timed out (use /retry to resend)"

                        Http.NetworkError_ ->
                            Err "HTTP error: network error (use /retry to resend)"
                )
        , timeout = Just 600000
        , tracker = Nothing
        }


parseResponse : ProviderKind -> String -> Result String String
parseResponse kind raw =
    let
        trimmed =
            String.trim raw

        errDec =
            D.field "error" (D.oneOf [ D.field "message" D.string, D.string ])

        joinTexts =
            D.list (D.oneOf [ D.field "text" D.string, D.succeed "" ]) |> D.map (String.join "")
    in
    if String.startsWith "{" trimmed then
        case D.decodeString errDec trimmed of
            Ok e ->
                Err ("Provider error: " ++ e)

            Err _ ->
                let
                    fullDec =
                        case kind of
                            AnthropicMessages ->
                                D.field "content" joinTexts

                            CodexResponses ->
                                D.oneOf [ D.field "output_text" D.string, D.field "output" (D.list (D.field "content" joinTexts) |> D.map (String.join "")) ]

                            OpenAiChat ->
                                D.field "choices" (D.index 0 (D.at [ "message", "content" ] D.string))
                in
                D.decodeString fullDec trimmed |> Result.mapError (\_ -> "Provider error: unrecognized JSON: " ++ String.left 300 trimmed)

    else
        let
            deltaDec =
                case kind of
                    CodexResponses ->
                        D.oneOf [ D.field "type" D.string |> D.andThen (\t -> if t == "response.output_text.delta" then D.field "delta" D.string else D.succeed ""), D.succeed "" ]

                    AnthropicMessages ->
                        D.oneOf [ D.field "type" D.string |> D.andThen (\t -> if t == "content_block_delta" then D.at [ "delta", "text" ] D.string else D.succeed ""), D.succeed "" ]

                    OpenAiChat ->
                        D.oneOf [ D.field "choices" (D.index 0 (D.at [ "delta", "content" ] D.string)), D.succeed "" ]

            evDec =
                D.map2 Tuple.pair deltaDec (D.oneOf [ errDec |> D.map Just, D.succeed Nothing ])

            step line acc =
                let
                    l =
                        String.trim line
                in
                if String.startsWith "data:" l then
                    let
                        payload =
                            String.trim (String.dropLeft 5 l)
                    in
                    if payload == "[DONE]" || String.isEmpty payload then
                        acc

                    else
                        case D.decodeString evDec payload of
                            Ok ( d, me ) ->
                                { text = acc.text ++ d, err = me |> Maybe.map Just |> Maybe.withDefault acc.err }

                            Err _ ->
                                acc

                else
                    acc

            res =
                List.foldl step { text = "", err = Nothing } (String.split "\n" raw)
        in
        case res.err of
            Just e ->
                Err ("Provider error: " ++ e)

            Nothing ->
                Ok res.text
