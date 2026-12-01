module Types exposing
    ( App
    , BootData
    , ChatMsg
    , Config
    , Conv
    , Msg(..)
    , Phase(..)
    , ProviderKind(..)
    , SavedProvider(..)
    , SetupChoice(..)
    , SetupStep(..)
    , ShResult
    , ShStep(..)
    )

{-| Centralized shared types for econaught, ordered top-down from App. -}

import Dict exposing (Dict)
import System


type alias App =
    { env : System.Environment
    , cfg : Config
    , envVars : Dict String String
    , codexAuthRaw : Maybe String
    , isTty : Bool
    , useColor : Bool
    , phase : Phase
    , conv : Conv
    , pendingJson : String
    , saving : Bool
    , dirty : Bool
    , pendingExit : Maybe Int
    }


type alias Conv =
    { messages : List ChatMsg
    , resumeAfterSwap : Bool
    }


type Phase
    = PhaseIdle
    | PhaseSetup SetupStep
    | PhaseAsking
    | PhaseRunningShell
    | PhaseSelfCompiling


type SetupChoice
    = ChoiceCodex
    | ChoiceGrok
    | ChoiceCustom


type SetupStep
    = SetupChoose (List SetupChoice)
    | SetupCustomUrl
    | SetupCustomModel String
    | SetupCustomKey { url : String, model : String }


type SavedProvider
    = SavedCodex
    | SavedGrok
    | SavedCustom { url : String, key : String, model : String }


type ProviderKind
    = CodexResponses
    | AnthropicMessages
    | OpenAiChat


type alias ChatMsg =
    { role : String
    , content : String
    }


type alias Config =
    { url : String
    , apiKey : String
    , accountId : String
    , model : String
    , dataDir : String
    , rootDir : String
    , selfBin : String
    , initialPrompt : Maybe String
    , resumed : Bool
    , explicitEndpoint : Bool
    , forceSetup : Bool
    , outCapBytes : Int
    }


type alias BootData =
    { env : System.Environment
    , args : List String
    , envVars : Dict String String
    , cwd : String
    , rootDir : String
    , selfBin : String
    , codexAuthRaw : Maybe String
    , savedProviderRaw : Maybe String
    , snapshotRaw : Maybe String
    , isTty : Bool
    }


type alias ShResult =
    { ok : Bool
    , code : Int
    , out : String
    , spawnErr : Bool
    }


type ShStep
    = ShUserCmd
    | ShCheckDiff
    | ShCompile
    | ShRollback
    | ShSaveProvider
    | ShReadSecret
    | ShExtract String


type Msg
    = BootReady BootData
    | GotLine (Maybe String)
    | GotContext { files : List String, eco : String }
    | GotHttp (Result String String)
    | GotSh ShStep ShResult
    | Saved String (Result String ())
    | PromptReady
    | Exit Int
    | NoOp
