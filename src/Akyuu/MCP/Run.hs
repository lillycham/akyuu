-- | Run a call of the ordinary, maintenance or topic tools on an open store.
--
-- The tools are the same operations as the CLI ("Akyuu.Ops"), and their results
-- are the same text ("Akyuu.Render"). An operation that fails gives a tool
-- result with @isError: true@ and the text of 'Akyuu.Error.describe'.
module Akyuu.MCP.Run
  ( runTool,
  )
where

import Akyuu.Error (AkyuuError (BadInput, BadName), describe)
import Akyuu.Frontend (checkFindings, contextLines, contextOf, neighbourText, readLogWithin, searchLines, sourceShow, walkInterrupted)
import Akyuu.GC (Policy (keepGenerations), defaultPolicy)
import Akyuu.Id (Id)
import Akyuu.Id qualified as Id
import Akyuu.Levels (LogView (Plain))
import Akyuu.MCP.Args (finish)
import Akyuu.MCP.Call (ContextArgs (ctxBudget, ctxCwd, ctxPage, ctxRefs, ctxTier), LogArgs (logFull, logLimit, logRef, logSince, logView), RememberArgs (remAbout, remKind, remText, remTopic), ReplaceArgs (repAbout, repText, repTopic, repVersion), ReviewArgs (reviewA, reviewAgent, reviewB, reviewNote), ToolCall (CallAdd, CallAddRef, CallAddTo, CallAmend, CallAppend, CallCheck, CallCompare, CallContext, CallGet, CallLog, CallNeighbours, CallNote, CallRecallQuery, CallRecallTopic, CallRefGet, CallRefList, CallRefSet, CallRemember, CallReplace, CallReview, CallRevise, CallSearch, CallSourceShow, CallSummarise, CallSupersede, CallUnfold))
import Akyuu.MCP.Config (McpConfig (mcpCwd, mcpHome, mcpHttp, mcpRelated, mcpSource, mcpTiersRef, mcpToolSet), ToolSet (Topic), defaultAuthor, isAbsoluteOrTilde)
import Akyuu.MCP.Tool (ToolResult, textResult)
import Akyuu.Memory (Memory (memBody))
import Akyuu.NewMemory (NewMemory (newAgent))
import Akyuu.Ops (Env, IdSpec, TopicView (tvAbout, tvId, tvMemory, tvMentionedBy, tvName), addMemory, addToTopic, addUnderRef, amendMemory, appendEpisode, compareMemories, firstLines, getMemory, listRefValues, noteEpisode, readLevels, readRef, recallQuery, recallTopic, relatedTopics, rememberTopic, replaceTopic, resolveId, reviewPair, reviseTopic, setRefTo, summariseLog, supersedeMemory, unfoldMemory)
import Akyuu.Refs (Expected (MustBe, MustBeAbsent), Ref (current), mkName, nameText)
import Akyuu.Render (compareLines, episodeLines, findingLines, idLine, logLines, memoryText, refLines, refListLinesWith, shortId, viewLines)
import Akyuu.Tier (Place (Place))
import Akyuu.Topic qualified as Topic
import Control.Monad.Trans.Except (ExceptT (ExceptT), runExceptT)
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Text qualified as T

-- | Run a tool call against an open store. The id prefixes of the call are
-- resolved first ('resolveId'): a prefix that names no memory, or more than
-- one, gives an error result. An error of the operation becomes a result
-- with 'resultIsError' and the text of 'describe'.
runTool :: McpConfig -> Env -> ToolCall IdSpec -> IO ToolResult
runTool cfg env c = do
  resolved <- runExceptT (traverse (ExceptT . resolveId env) c)
  either (pure . failed) (fmap (either failed id) . runResolved cfg env) resolved
  where
    failed e = textResult (describe e) True

-- | Run a call whose ids are resolved.
runResolved :: McpConfig -> Env -> ToolCall Id -> IO (Either AkyuuError ToolResult)
runResolved cfg env c = case c of
  CallAdd d -> idResult <$> addMemory env (finish d)
  CallAddRef r d -> idResult <$> addUnderRef env r (finish d)
  CallGet t -> do
    i <- either (fmap (fmap current) . readRef env) (pure . Right) t
    case i of
      Left e -> pure (Left e)
      Right x -> fmap (\m -> ok (idLine x <> "\n" <> memoryText m)) <$> getMemory env x
  CallSupersede n old d -> idResult <$> supersedeMemory env n (Just old) (finish d)
  -- Ids in a list are cut to 12 digits: a prefix names the memory again.
  CallSearch md o q -> fmap (lines' "No matches.") <$> searchLines shortId env md o q
  CallNeighbours i -> fmap (lines' "This memory has no edges or links.") <$> neighbourText shortId env i
  CallCompare a b -> fmap (lines' "" . compareLines) <$> compareMemories env a b
  CallReview r ->
    fmap (const (ok ("reviewed " <> Id.render (reviewA r) <> " " <> Id.render (reviewB r))))
      <$> reviewPair env (reviewA r) (reviewB r) (reviewAgent r) (reviewNote r)
  CallAmend n e a es -> idResult <$> amendMemory env n (Just e) a es
  CallRefGet n h -> fmap (lines' "" . refLines h) <$> readRef env n
  CallRefSet n e i -> fmap (lines' "" . refLines False) <$> setRefTo env n (maybe MustBeAbsent MustBe e) i
  CallAppend n d -> idResult <$> appendEpisode env n (finish d)
  CallLog a -> case logView a of
    Plain ->
      fmap (\w -> textResult (T.intercalate "\n" (logLines (if logFull a then Id.render else shortId) (logFull a) w)) (walkInterrupted w))
        <$> readLogWithin env (logRef a) (logLimit a) (logSince a)
    view -> do
      levels <- readLevels env (logRef a)
      pure $
        levels >>= \ls -> case viewLines (logFull a) view ls of
          Left t -> Left (BadInput t)
          Right xs -> Right (lines' "" xs)
  CallSummarise n level ss m -> idResult <$> summariseLog env n level ss m
  CallUnfold i -> fmap (lines' "" . concatMap (episodeLines True)) <$> unfoldMemory env i
  CallSourceShow i before after ->
    fmap (\(ls, allShown) -> textResult (T.intercalate "\n" ls) (not allShown)) <$> sourceShow env (fromMaybe [] (mcpSource cfg)) i before after
  CallRefList -> do
    r <- listRefValues env
    case r of
      Left e -> pure (Left e)
      Right rs -> do
        firsts <- firstLines env (map snd rs)
        pure (Right (lines' "There are no refs." (refListLinesWith shortId firsts rs)))
  CallContext a -> withManifest $ \manifest -> case placeOf (ctxCwd a) of
    Left err -> pure (Left err)
    Right p ->
      let addHint ls =
            if mcpHttp cfg && ctxCwd a == Nothing && mcpCwd cfg == Nothing
              then ls <> ["", "(No cwd was given, so directory-specific project refs were not included. Pass cwd to include them.)"]
              else ls
       in fmap (lines' "" . addHint . contextLines (ctxBudget a) (ctxPage a)) <$> contextOf env manifest (ctxTier a) p (ctxRefs a)
  CallNote cwd ag d -> withManifest $ \manifest -> case placeOf cwd of
    Left err -> pure (Left err)
    Right Nothing -> pure (Left (BadInput "The server does not know its directory. Give cwd."))
    Right (Just p) -> do
      let m = finish d
      r <- noteEpisode env manifest p m {newAgent = fromMaybe author ag}
      pure (fmap (\(n, i) -> ok (if mcpToolSet cfg == Topic then Topic.renderNoted n else "noted in " <> nameText n <> " " <> Id.render i)) r)
  CallRecallQuery q l ->
    fmap (\es -> ok (if null es then Topic.noMatch else T.intercalate "\n\n" (map (Topic.renderEntry 600) es))) <$> recallQuery env l q
  CallRecallTopic n -> do
    r <- recallTopic env n
    case r of
      Left e -> pure (Left e)
      Right v -> do
        rel <- relatedFor v
        pure (Right (ok (Topic.renderTopic (tvName v) (tvId v) (tvMemory v) (tvAbout v) (tvMentionedBy v) rel)))
  CallRemember a ->
    fmap (\(i, close) -> ok (Topic.renderMade (remTopic a) i close)) <$> rememberTopic env (remTopic a) author (remKind a) (remText a) (remAbout a)
  CallAddTo n t -> withManifest $ \mf ->
    fmap (\(i, _) -> ok (Topic.renderAdded n i)) <$> addToTopic env mf author n t
  CallRevise n es -> withManifest $ \mf ->
    fmap (\(i, m) -> ok (Topic.renderRevised n i (Topic.changedLines es (memBody m)))) <$> reviseTopic env mf author n es
  CallReplace a -> withManifest $ \mf ->
    fmap (\(i, _) -> ok (Topic.renderReplaced (repTopic a) i)) <$> replaceTopic env mf author (repTopic a) (repVersion a) (repText a) (repAbout a)
  CallCheck o ks s ->
    fmap (\(fs, rs) -> lines' "" (findingLines shortId rs fs)) <$> checkFindings env (keepGenerations defaultPolicy) o ks s
  where
    ok t = textResult t False
    idResult = fmap (ok . Id.render)
    lines' empty ls = ok (if null ls then empty else T.intercalate "\n" ls)
    author = defaultAuthor cfg
    -- The topics that go with a topic, unless the setting is off. The topics
    -- that the view shows already are not listed again.
    relatedFor v = case (mcpRelated cfg, mkName (mcpTiersRef cfg)) of
      (Just rc, Right mf) -> relatedTopics env mf rc (Set.fromList (tvAbout v <> tvMentionedBy v)) (tvName v)
      _ -> pure []
    -- Context, notes and the topic writers need the manifest, to find the
    -- refs and the logs that it names.
    withManifest act = case mkName (mcpTiersRef cfg) of
      Left e -> pure (Left (BadName (mcpTiersRef cfg) e))
      Right mf -> act mf
    -- The place of the session: the directory that the caller gave, with the
    -- home directory of the server, or else where the server runs.
    placeOf (Just d)
      | mcpHttp cfg && not (isAbsoluteOrTilde d) = Left (BadInput "cwd must be an absolute path (starting with '/' or '~').")
      | otherwise = Right (Just (Place (mcpHome cfg) d))
    placeOf Nothing = Right (Place (mcpHome cfg) <$> mcpCwd cfg)
