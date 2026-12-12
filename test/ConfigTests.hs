{-# LANGUAGE OverloadedStrings #-}

module ConfigTests (configTests) where

import Akyuu.Config (Config (cfgAgent, cfgEmbed, cfgFile, cfgNotes, cfgParallel, cfgPolicyRef, cfgRelated, cfgRoot, cfgSourceMcp, cfgSourceRoots, cfgTiersRef), ConfigError (ConfigInvalid, UnknownProfile), EmbedSettings (esArgs, esCommand, esCommandEnv, esKey, esMin, esProfile, esQueryPrefix, esSource, esTimeout), FileConfig (fcProfiles), Profile (prArgs, prKey), Source (Default, FromEnv, FromFile, FromFlag), Sourced (Sourced, sValue), expandHome, parseConfigText, parseLegacy, resolve, resolveWithProfile)
import Akyuu.Source (Root (Root))
import Data.Either (isLeft)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertBool, assertFailure, testCase, (@?=))

configTests :: TestTree
configTests = testGroup "Akyuu.Config" [fileCases, resolveCases]

full :: Text
full =
  T.unlines
    [ "root = \"~/notes\"",
      "policy-ref = \"me/policy\"",
      "agent = \"me\"",
      "",
      "[embed]",
      "profile = \"nomic\"",
      "",
      "[embed.profiles.nomic]",
      "command = \"akyuu-embed-llama\"",
      "key = \"llama:nomic\"",
      "query-prefix = \"search_query: \"",
      "min = 0.55",
      "timeout = 60",
      "args = { gguf = \"/m/nomic.gguf\", idle = 120, api-model = \"nomic\" }",
      "",
      "[embed.profiles.gemma]",
      "command = \"akyuu-embed-llama\"",
      "key = \"llama:gemma\""
    ]

parsed :: Text -> IO FileConfig
parsed t = either (assertFailure . show) (pure . fst) (parseConfigText t)

fileCases :: TestTree
fileCases =
  testGroup
    "the file"
    [ testCase "a whole file is read, and args may be numbers" $ do
        fc <- parsed full
        Map.keys (fcProfiles fc) @?= ["gemma", "nomic"]
        fmap prKey (Map.lookup "nomic" (fcProfiles fc)) @?= Just "llama:nomic"
        fmap prArgs (Map.lookup "nomic" (fcProfiles fc)) @?= Just (Map.fromList [("api-model", "nomic"), ("gguf", "/m/nomic.gguf"), ("idle", "120")]),
      testCase "an unknown key is a warning with its line" $
        case parseConfigText "agnet = \"me\"\n" of
          Right (_, [w]) -> assertBool (T.unpack w) ("agnet" `T.isInfixOf` w && "1:" `T.isInfixOf` w)
          other -> assertFailure (show other),
      testCase "TOML that does not parse is an error" $
        assertBool "error" (isLeft (parseConfigText "root = \n")),
      testCase "a value of the wrong type is an error" $
        assertBool "error" (isLeft (parseConfigText "[embed.profiles.a]\ncommand = \"c\"\nkey = \"k\"\ntimeout = \"soon\"\n")),
      testCase "a profile needs a command and a key" $
        assertBool "error" (isLeft (parseConfigText "[embed.profiles.a]\ncommand = \"c\"\n")),
      testCase "an argument that would be a variable of akyuu is an error" $
        assertBool "error" (isLeft (parseConfigText "[embed.profiles.a]\ncommand = \"c\"\nkey = \"k\"\nargs = { role = \"x\" }\n")),
      testCase "arguments that fold to the same environment variable are an error" $ do
        assertBool "punctuation collision" (isLeft (parseConfigText "[embed.profiles.a]\ncommand = \"c\"\nkey = \"k\"\nargs = { \"api-key\" = \"1\", \"api.key\" = \"2\" }\n"))
        assertBool "case collision" (isLeft (parseConfigText "[embed.profiles.a]\ncommand = \"c\"\nkey = \"k\"\nargs = { url = \"1\", URL = \"2\" }\n")),
      testCase "a minimum out of range is an error" $
        assertBool "error" (isLeft (parseConfigText "[embed.profiles.a]\ncommand = \"c\"\nkey = \"k\"\nmin = 2\n")),
      testCase "embed.env lines are read as before" $
        parseLegacy "# c\nexport A=1\r\nB = two words\nC='q'\nnot a line\n" @?= [("A", "1"), ("B", " two words"), ("C", "q")],
      testCase "~ is the home directory" $ do
        expandHome (Just "/home/me") "~/notes" @?= "/home/me/notes"
        expandHome Nothing "~/notes" @?= "~/notes"
        expandHome (Just "/home/me") "/abs" @?= "/abs"
    ]

-- Resolve with the file 'full' at /c.toml.
withFull :: [(String, String)] -> IO (Either ConfigError Config)
withFull env = (\fc -> resolve env (Just ("/c.toml", fc)) Nothing) <$> parsed full

ok :: Either ConfigError Config -> IO Config
ok = either (assertFailure . show) pure

resolveCases :: TestTree
resolveCases =
  testGroup
    "resolve"
    [ testCase "with nothing set, the defaults hold and meaning search is off" $ do
        c <- ok (resolve [] Nothing Nothing)
        cfgRoot c @?= Nothing
        cfgPolicyRef c @?= Sourced "policy/memory" Default
        cfgTiersRef c @?= Sourced "policy/tiers" Default
        cfgAgent c @?= Sourced "agent" Default
        cfgEmbed c @?= Nothing
        cfgFile c @?= Nothing,
      testCase "the file sets what the environment does not, and ~ expands" $ do
        c <- ok =<< withFull [("HOME", "/home/me"), ("AKYUU_AGENT", "codex")]
        cfgRoot c @?= Just (Sourced "/home/me/notes" (FromFile "/c.toml"))
        cfgPolicyRef c @?= Sourced "me/policy" (FromFile "/c.toml")
        cfgAgent c @?= Sourced "codex" (FromEnv "AKYUU_AGENT")
        cfgFile c @?= Just "/c.toml",
      testCase "an empty variable is no value" $ do
        c <- ok =<< withFull [("AKYUU_ROOT", ""), ("HOME", "/h")]
        cfgRoot c @?= Just (Sourced "/h/notes" (FromFile "/c.toml")),
      testCase "related topics are on by default, and no namespace is parallel" $ do
        c <- ok (resolve [] Nothing Nothing)
        cfgRelated c @?= Sourced True Default
        cfgParallel c @?= Sourced [] Default,
      testCase "the [topic] table of the file sets both, and the environment wins" $ do
        fc <- parsed "[topic]\nrelated = false\nparallel = [\"work/projects/\", \" lab \", \"\"]\n"
        c <- ok (resolve [] (Just ("/c.toml", fc)) Nothing)
        cfgRelated c @?= Sourced False (FromFile "/c.toml")
        cfgParallel c @?= Sourced ["work/projects", "lab"] (FromFile "/c.toml")
        e <- ok (resolve [("AKYUU_TOPIC_RELATED", "Yes"), ("AKYUU_TOPIC_PARALLEL", "a/b, c/d/")] (Just ("/c.toml", fc)) Nothing)
        cfgRelated e @?= Sourced True (FromEnv "AKYUU_TOPIC_RELATED")
        cfgParallel e @?= Sourced ["a/b", "c/d"] (FromEnv "AKYUU_TOPIC_PARALLEL"),
      testCase "a value of the environment that is no truth value is left out, with a note" $ do
        c <- ok (resolve [("AKYUU_TOPIC_RELATED", "maybe")] Nothing Nothing)
        cfgRelated c @?= Sourced True Default
        assertBool "note" (any ("AKYUU_TOPIC_RELATED" `T.isInfixOf`) (cfgNotes c)),
      testCase "no source roots by default, and the MCP tool for sources is off" $ do
        c <- ok (resolve [] Nothing Nothing)
        cfgSourceRoots c @?= Sourced [] Default
        cfgSourceMcp c @?= Sourced False Default,
      testCase "the [source] table sets the roots and the MCP flag, and ~ expands" $ do
        fc <- parsed "[source]\nmcp = true\nroots = [{ format = \"claude-code\", path = \"~/.claude/projects\" }, { format = \"claude-code\", path = \"/arc/claude\" }]\n"
        c <- ok (resolve [("HOME", "/home/me")] (Just ("/c.toml", fc)) Nothing)
        cfgSourceMcp c @?= Sourced True (FromFile "/c.toml")
        cfgSourceRoots c @?= Sourced [Root "claude-code" "/home/me/.claude/projects", Root "claude-code" "/arc/claude"] (FromFile "/c.toml"),
      testCase "[[source.roots]] tables work too" $ do
        fc <- parsed "[[source.roots]]\nformat = \"claude-code\"\npath = \"/a\"\n\n[[source.roots]]\nformat = \"claude-code\"\npath = \"/b\"\n"
        c <- ok (resolve [] (Just ("/c.toml", fc)) Nothing)
        map (\(Root _ p) -> p) (sValue (cfgSourceRoots c)) @?= ["/a", "/b"],
      testCase "a [source] table with only the flag has no roots" $ do
        fc <- parsed "[source]\nmcp = false\n"
        c <- ok (resolve [] (Just ("/c.toml", fc)) Nothing)
        cfgSourceMcp c @?= Sourced False (FromFile "/c.toml")
        cfgSourceRoots c @?= Sourced [] Default,
      testCase "roots of every known format are accepted" $ do
        fc <- parsed "[source]\nroots = [{ format = \"claude-code\", path = \"/a\" }, { format = \"codex\", path = \"/b\" }, { format = \"omp\", path = \"/c\" }]\n"
        c <- ok (resolve [] (Just ("/c.toml", fc)) Nothing)
        map (\(Root f _) -> f) (sValue (cfgSourceRoots c)) @?= ["claude-code", "codex", "omp"],
      testCase "a root with a format that akyuu does not know is refused" $
        case parseConfigText "[source]\nroots = [{ format = \"nope\", path = \"/x\" }]\n" of
          Left es -> assertBool "names the setting" (any ("source.roots" `T.isInfixOf`) es)
          Right _ -> assertFailure "expected an error",
      testCase "a root with an empty path is refused" $
        case parseConfigText "[source]\nroots = [{ format = \"claude-code\", path = \"  \" }]\n" of
          Left es -> assertBool "names the setting" (any ("source.roots" `T.isInfixOf`) es)
          Right _ -> assertFailure "expected an error",
      testCase "the profile of the file is used, with its defaults filled in" $ do
        c <- ok =<< withFull []
        e <- maybe (assertFailure "no profile") pure (cfgEmbed c)
        (esProfile e, esKey e, esQueryPrefix e, esMin e, esTimeout e) @?= ("nomic", "llama:nomic", "search_query: ", Just 0.55, 60)
        esSource e @?= FromFile "/c.toml",
      testCase "the arguments go to the command as variables" $ do
        c <- ok =<< withFull [("PATH", "/bin"), ("AKYUU_EMBED_GGUF", "/old.gguf")]
        e <- maybe (assertFailure "no profile") pure (cfgEmbed c)
        lookup "AKYUU_EMBED_GGUF" (esCommandEnv e) @?= Just "/m/nomic.gguf"
        lookup "AKYUU_EMBED_API_MODEL" (esCommandEnv e) @?= Just "nomic"
        lookup "AKYUU_EMBED_IDLE" (esCommandEnv e) @?= Just "120"
        lookup "PATH" (esCommandEnv e) @?= Just "/bin"
        length (filter ((== "AKYUU_EMBED_GGUF") . fst) (esCommandEnv e)) @?= 1
        esArgs e @?= [("api-model", "nomic"), ("gguf", "/m/nomic.gguf"), ("idle", "120")],
      testCase "AKYUU_EMBED_PROFILE picks another profile" $ do
        c <- ok =<< withFull [("AKYUU_EMBED_PROFILE", "gemma")]
        fmap esKey (cfgEmbed c) @?= Just "llama:gemma"
        fmap esSource (cfgEmbed c) @?= Just (FromEnv "AKYUU_EMBED_PROFILE"),
      testCase "flag profile overrides AKYUU_EMBED_PROFILE and tags FromFlag" $ do
        fc <- parsed full
        c <- ok (resolveWithProfile (Just "gemma") [("AKYUU_EMBED_PROFILE", "nomic")] (Just ("/c.toml", fc)) Nothing)
        fmap esKey (cfgEmbed c) @?= Just "llama:gemma"
        fmap esSource (cfgEmbed c) @?= Just FromFlag,
      testCase "a profile that is not there is an error that names the others" $ do
        r <- withFull [("AKYUU_EMBED_PROFILE", "nope")]
        r @?= Left (UnknownProfile "nope" (FromEnv "AKYUU_EMBED_PROFILE") ["gemma", "nomic"]),
      testCase "one profile needs no name; two need embed.profile" $ do
        one <- parsed "[embed.profiles.only]\ncommand = \"c\"\nkey = \"k\"\n"
        fmap esProfile . cfgEmbed <$> resolve [] (Just ("/c.toml", one)) Nothing @?= Right (Just "only")
        two <- parsed "[embed.profiles.a]\ncommand = \"c\"\nkey = \"k\"\n[embed.profiles.b]\ncommand = \"c\"\nkey = \"k\"\n"
        case resolve [] (Just ("/c.toml", two)) Nothing of
          Left (ConfigInvalid _ _) -> pure ()
          other -> assertFailure (show other),
      testCase "the numbers of the environment win over the profile, and bad ones are notes" $ do
        c <- ok =<< withFull [("AKYUU_EMBED_MIN", "0.6"), ("AKYUU_EMBED_TIMEOUT", "soon")]
        fmap esMin (cfgEmbed c) @?= Just (Just 0.6)
        fmap esTimeout (cfgEmbed c) @?= Just 60
        length (cfgNotes c) @?= 1,
      testCase "AKYUU_EMBED_COMMAND makes the environment profile, over the file" $ do
        c <- ok =<< withFull [("AKYUU_EMBED_COMMAND", "cat"), ("AKYUU_EMBED_MODEL", "m"), ("AKYUU_EMBED_QUERY_PREFIX", "q: ")]
        e <- maybe (assertFailure "no profile") pure (cfgEmbed c)
        (esProfile e, esCommand e, esKey e, esQueryPrefix e) @?= ("environment", "cat", "m", "q: "),
      testCase "embed.env is under the environment" $ do
        c <- ok (resolve [("AKYUU_EMBED_MODEL", "env")] Nothing (Just ("/e.env", [("AKYUU_EMBED_COMMAND", "cat"), ("AKYUU_EMBED_MODEL", "file")])))
        fmap (\e -> (esCommand e, esKey e, esSource e)) (cfgEmbed c) @?= Just ("cat", "env", FromFile "/e.env")
        cfgFile c @?= Just "/e.env"
    ]
