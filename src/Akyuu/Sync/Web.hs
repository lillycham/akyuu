{-# LANGUAGE TemplateHaskell #-}

-- | A read-only topic browser. Each response is one complete checkpoint bundle.
module Akyuu.Sync.Web (readView, staticPage, route, application, serve) where

import Akyuu.Id qualified as Id
import Akyuu.Levels qualified as Levels
import Akyuu.Memory (Memory (memBody, memCreated))
import Akyuu.Refs (nameText)
import Akyuu.Sync.Checkpoint (CheckpointId (CheckpointId), checkpointText)
import Akyuu.Sync.Context (ContextOptions (logOptions), configuredWith, reportJSON)
import Akyuu.Sync.Logs (LogPageOptions (LogPageOptions, pageNumber, pageSize, recentWhole), pageJSON, pageUnchecked)
import Akyuu.Sync.Repository (RepositoryError (UnacceptedObject), readMemory, snapshotId)
import Akyuu.Sync.Search (searchJSON, searchViews)
import Akyuu.Sync.Topics (LocalReplica, TopicError (ConfigurationChanged, InvalidInput, StorageError), TopicStatus (LogTopic), TopicView (viewName, viewStatus), captureSnapshot, errorJSON, topicNames, topicViewAt, viewJSON)
import Akyuu.Web.Http (WebRequest (reqMethod, reqPath, reqQuery), WebResponse, boundedInt, errorResponse, htmlResponse, jsonResponse, readOnlyApplication, serveReadOnly, wrongMethod)
import Akyuu.Web.Page (dataPage, withFonts)
import Control.Monad (when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT (ExceptT), runExceptT, throwE)
import Data.Aeson (Value, object, (.=))
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.Containers.ListUtils (nubOrd)
import Data.FileEmbed (embedFile)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Network.Wai (Application)

page :: ByteString
page = withFonts $(embedFile "web/replica.html")

readView :: LocalReplica -> ContextOptions -> Maybe Text -> Int -> IO (Either TopicError Value)
readView local options = readViewChecked local options Nothing

readViewChecked :: LocalReplica -> ContextOptions -> Maybe Text -> Maybe Text -> Int -> IO (Either TopicError Value)
readViewChecked local options expected query limit = runExceptT $ do
  snapshot <- ExceptT (captureSnapshot local)
  let checkpoint = checkpointText (snapshotId snapshot)
  case expected of
    Just previous | previous /= checkpoint -> throwE ConfigurationChanged
    _ -> pure ()
  -- The browser binds every page to one checkpoint (above), which is stricter
  -- than the log version rule, so it reads pages without that rule.
  topics <- traverse (ExceptT . topicViewAt snapshot) (topicNames snapshot)
  -- Page each log once. The configured context takes its pages from here.
  paged <- liftIO (traverse (\topic -> (viewName topic,) <$> pageUnchecked snapshot (viewName topic) (logOptions options)) (filter ((== LogTopic) . viewStatus) topics))
  let logs = [either (\err -> object ["ref" .= nameText name, "error" .= errorJSON err]) pageJSON result | (name, result) <- paged]
      pages = Map.fromList paged
      topicMap = Map.fromList [(viewName topic, topic) | topic <- topics]
      viewOf name = maybe (topicViewAt snapshot name) (pure . Right) (Map.lookup name topicMap)
      pageOf name = maybe (pageUnchecked snapshot name (logOptions options)) pure (Map.lookup name pages)
  context <- ExceptT (configuredWith viewOf pageOf snapshot options)
  search <- traverse (\text -> ExceptT (searchViews (snapshotId snapshot) topics [] text limit)) query
  pure (object ["checkpoint" .= checkpoint, "topics" .= map viewJSON topics, "logs" .= logs, "context" .= reportJSON context, "search" .= fmap searchJSON search])

staticPage :: LocalReplica -> ContextOptions -> IO (Either TopicError ByteString)
staticPage local options = fmap (dataPage page) <$> readView local options Nothing 20

serve :: LocalReplica -> ContextOptions -> Int -> (Int -> IO ()) -> IO ()
serve local options port = serveReadOnly port (route local options)

application :: Int -> LocalReplica -> ContextOptions -> Application
application port local options = readOnlyApplication port (route local options)

-- | Answer one request. It reads the replica again each time.
route :: LocalReplica -> ContextOptions -> WebRequest -> IO WebResponse
route local options request
  | reqMethod request /= "GET" = pure (wrongMethod "GET" "This browser is read only. Use GET.")
  | otherwise = case reqPath request of
      [] -> pure (htmlResponse page)
      ["api", "source"] -> withParameters sourceParameters $ \(expected, digest) -> runExceptT $ do
        snapshot <- ExceptT (captureSnapshot local)
        let CheckpointId checkpoint = snapshotId snapshot
        when (checkpoint /= expected) (throwE ConfigurationChanged)
        memory <- ExceptT (first StorageError <$> readMemory snapshot digest)
        pure (object ["checkpoint" .= Id.render checkpoint, "memory" .= Id.render digest, "body" .= memBody memory, "created" .= memCreated memory, "sources" .= map Id.render (Levels.sources memory)])
      ["api", "view"] -> withParameters parameters $ \(query, limit, pages, expected) ->
        readViewChecked local options {logOptions = pages} expected query limit
      _ -> pure (errorResponse 404 "No such endpoint.")
  where
    withParameters given run = case given of
      Left message -> pure (errorResponse 400 message)
      Right parsed -> either (\err -> jsonResponse (statusOf err) (errorJSON err)) (jsonResponse 200) <$> run parsed
    statusOf err = case err of
      ConfigurationChanged -> 409
      InvalidInput _ -> 400
      StorageError (UnacceptedObject _) -> 400
      _ -> 500
    pairs = reqQuery request
    sourceParameters
      | length pairs /= 2 || map fst pairs `notSameKeys` ["checkpoint", "memory"] = Left "Give one checkpoint and one source memory ID."
      | otherwise = (,) <$> identifier "checkpoint" <*> identifier "memory"
    notSameKeys a b = any (`notElem` b) a || length (nubOrd a) /= length b
    identifier key = case lookup key pairs of
      Just (Just text) -> first (const (key <> " needs a complete ID.")) (Id.parse text)
      _ -> Left (key <> " needs a value.")
    parameters
      | any (\(key, _) -> key `notElem` ["q", "limit", "log_page", "log_limit", "log_keep", "checkpoint"]) pairs = Left "Unknown query parameter."
      | length pairs /= length (nubOrd (map fst pairs)) = Left "Duplicate query parameter."
      | otherwise = do
          limit <- numeric "limit" 20 1 100
          query <- case lookup "q" pairs of
            Nothing -> Right Nothing
            Just (Just text) | not (T.null (T.strip text)) -> Right (Just text)
            _ -> Left "q needs a search word."
          number <- numeric "log_page" (pageNumber (logOptions options)) 1 4096
          size <- numeric "log_limit" (pageSize (logOptions options)) 1 100
          keep <- numeric "log_keep" (recentWhole (logOptions options)) 0 4096
          expected <- case lookup "checkpoint" pairs of
            Nothing -> Right Nothing
            Just (Just text) | either (const False) (const True) (Id.parse text) -> Right (Just text)
            _ -> Left "checkpoint needs a complete checkpoint ID."
          when (number > 1 && expected == Nothing) (Left "Further log pages require the checkpoint from the first response.")
          Right (query, limit, LogPageOptions number size keep (expected >>= either (const Nothing) Just . Id.parse), expected)
    numeric :: Text -> Int -> Int -> Int -> Either Text Int
    numeric key fallback lower upper = case lookup key pairs of
      Nothing -> Right fallback
      Just (Just text) -> maybe (Left (key <> " is outside the supported range.")) Right (boundedInt lower upper text)
      _ -> Left (key <> " needs a value.")
