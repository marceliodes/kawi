import 'dart:async';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/features/reader/models/reading_anchor.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/services/tts_engine_bridge.dart';
import 'package:kawi/features/tts/services/tts_isolate_worker.dart';

class _SpyIdleBridge extends MockTtsEngineBridge {
  _SpyIdleBridge(this.spyPort);

  final SendPort spyPort;

  @override
  Future<void> initialize({
    required TtsVoiceModel voice,
    RootIsolateToken? rootIsolateToken,
  }) async {
    await super.initialize(voice: voice, rootIsolateToken: rootIsolateToken);
    spyPort.send('init');
  }

  @override
  Future<void> dispose() async {
    await super.dispose();
    spyPort.send('dispose');
  }
}

void Function(SendPort) _spyIdleEntryPoint(
  SendPort spySendPort,
  Duration idleTimeout,
) {
  return TtsIsolateWorker.entryPointWithBridge(
    () => _SpyIdleBridge(spySendPort),
    lookaheadDepth: 1,
    idleUnloadTimeout: idleTimeout,
  );
}

void main() {
  group('TtsIsolateWorker & Message Bridge', () {
    late ReceivePort fromWorkerPort;
    late StreamController<dynamic> broadcastController;
    late SendPort toWorkerPort;
    late Isolate isolate;

    setUp(() async {
      fromWorkerPort = ReceivePort();
      broadcastController = StreamController<dynamic>.broadcast();
      fromWorkerPort.listen(broadcastController.add);

      final readyCompleter = Completer<SendPort>();

      broadcastController.stream.listen((message) {
        if (message is IsolateReadyEvent) {
          readyCompleter.complete(message.isolateSendPort);
        }
      });

      isolate = await Isolate.spawn(
        TtsIsolateWorker.entryPoint,
        fromWorkerPort.sendPort,
      );

      toWorkerPort = await readyCompleter.future;
    });

    tearDown(() {
      toWorkerPort.send(const DisposeCommand());
      isolate.kill(priority: Isolate.immediate);
      fromWorkerPort.close();
      broadcastController.close();
    });

    test(
      'splits text into sentences and emits updated totalSentences',
      () async {
        final stateCompleter = Completer<TtsState>();

        broadcastController.stream.listen((message) {
          if (message is StateUpdatedEvent) {
            if (!stateCompleter.isCompleted) {
              stateCompleter.complete(message.state);
            }
          }
        });

        const sampleText =
            'Hello world! This is Dr. Smith speaking. '
            'We have 3.14 units left.\n\nHere is a new paragraph.';

        toWorkerPort.send(const LoadTextCommand(sampleText));

        final state = await stateCompleter.future;
        expect(state.totalSentences, equals(4));
        expect(state.currentSentenceIndex, equals(0));
        expect(state.currentSentenceText, equals('Hello world!'));
        expect(state.playbackState, equals(TtsPlaybackState.stopped));
      },
    );

    test('LoadTextCommand normalizes soft line breaks within paragraphs without cutting clauses', () async {
      final stateCompleter = Completer<TtsState>();

      broadcastController.stream.listen((message) {
        if (message is StateUpdatedEvent) {
          if (!stateCompleter.isCompleted) {
            stateCompleter.complete(message.state);
          }
        }
      });

      const softBreakText =
          'IT WAS the best of times,\n'
          'it was the worst of times.\n\n'
          'Second paragraph starts here.';

      toWorkerPort.send(const LoadTextCommand(softBreakText));

      final state = await stateCompleter.future;
      expect(state.totalSentences, equals(2));
      expect(
        state.currentSentenceText,
        equals('It was the best of times, it was the worst of times.'),
      );
    });

    test('LoadTextCommand filters out image markers and HTML tags without adding empty sentences', () async {
      final stateCompleter = Completer<TtsState>();

      broadcastController.stream.listen((message) {
        if (message is StateUpdatedEvent) {
          if (!stateCompleter.isCompleted) {
            stateCompleter.complete(message.state);
          }
        }
      });

      const textWithTags =
          '[image:cover]\n\n'
          '<p>First real sentence.</p>\n\n'
          '[image:1]\n\n'
          'Second real sentence.\n\n'
          '[image]';

      toWorkerPort.send(const LoadTextCommand(textWithTags));

      final state = await stateCompleter.future;
      expect(state.totalSentences, equals(2));
      expect(state.currentSentenceText, equals('First real sentence.'));
    });

    test('LoadTextCommand discards non-alphanumeric chunks so sentence 1 begins directly with chapter title', () async {
      final stateCompleter = Completer<TtsState>();

      broadcastController.stream.listen((message) {
        if (message is StateUpdatedEvent) {
          if (!stateCompleter.isCompleted) {
            stateCompleter.complete(message.state);
          }
        }
      });

      const chapterText =
          '[image:cover.jpg] [image:1]\n\n'
          '[]\n\n'
          '* * *\n\n'
          'Chapter 1: The Diary (Part 1)\n\n'
          'It was a dark and quiet evening.';

      toWorkerPort.send(const LoadTextCommand(chapterText));

      final state = await stateCompleter.future;
      expect(state.totalSentences, equals(2));
      expect(state.currentSentenceIndex, equals(0));
      expect(
        state.currentSentenceText,
        equals('Chapter 1: The Diary (Part 1)'),
      );
    });

    Future<void> waitUntil(
      bool Function() predicate, {
      Duration timeout = const Duration(seconds: 5),
    }) async {
      final deadline = DateTime.now().add(timeout);
      while (!predicate()) {
        if (DateTime.now().isAfter(deadline)) {
          fail('Timed out after ${timeout.inMilliseconds}ms waiting for isolate condition.');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    test(
      'zero-model safeguard: play without voice emits TtsErrorEvent',
      () async {
        final loadedCompleter = Completer<void>();
        final errorCompleter = Completer<TtsErrorEvent>();
        final sub = broadcastController.stream.listen((msg) {
          if (msg is StateUpdatedEvent &&
              msg.state.totalSentences == 1 &&
              !loadedCompleter.isCompleted) {
            loadedCompleter.complete();
          } else if (msg is TtsErrorEvent && !errorCompleter.isCompleted) {
            errorCompleter.complete(msg);
          }
        });

        toWorkerPort.send(const LoadTextCommand('Test sentence.'));
        await loadedCompleter.future.timeout(const Duration(seconds: 5));

        toWorkerPort.send(const PlayCommand());
        final error = await errorCompleter.future.timeout(
          const Duration(seconds: 5),
        );
        expect(error.errorMessage, contains('No TTS engine downloaded.'));
        await sub.cancel();
      },
    );

    test('play, pause, next, and utterance completion cycle', () async {
      final events = <TtsEvent>[];
      final subscription = broadcastController.stream.listen((msg) {
        if (msg is TtsEvent) {
          events.add(msg);
        }
      });

      const mockVoice = TtsVoiceModel(
        id: 'test-mock-voice',
        name: 'Mock Test Voice',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );
      toWorkerPort.send(const ConfigureVoiceCommand(voice: mockVoice));

      // Wait until voice is configured
      while (!events.any(
        (e) => e is StateUpdatedEvent && e.state.hasInstalledModels,
      )) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      const sampleText = 'Sentence one. Sentence two! Sentence three?';
      toWorkerPort.send(const LoadTextCommand(sampleText));

      // Wait until text is loaded
      while (!events.any(
        (e) => e is StateUpdatedEvent && e.state.totalSentences == 3,
      )) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      // 1. Play
      toWorkerPort.send(const PlayCommand());
      while (!events.any((e) => e is SpeakChunkEvent && e.sentenceIndex == 0)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      final speakEvent1 = events.whereType<SpeakChunkEvent>().last;
      expect(speakEvent1.sentenceIndex, equals(0));
      expect(speakEvent1.text, equals('Sentence one.'));

      // 2. Utterance completion moves to sentence two
      toWorkerPort.send(const UtteranceCompletedCommand());
      while (!events.any((e) => e is SpeakChunkEvent && e.sentenceIndex == 1)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      final speakEvent2 = events.whereType<SpeakChunkEvent>().last;
      expect(speakEvent2.sentenceIndex, equals(1));
      expect(speakEvent2.text, equals('Sentence two!'));

      // 3. Pause
      toWorkerPort.send(const PauseCommand());
      while (!events.any((e) => e is PauseAudioEvent)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(events.whereType<PauseAudioEvent>().isNotEmpty, isTrue);

      // 4. Next sentence
      toWorkerPort.send(const NextSentenceCommand());
      while (!events.any(
        (e) => e is StateUpdatedEvent && e.state.currentSentenceIndex == 2,
      )) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      final stateUpdated = events.whereType<StateUpdatedEvent>().last;
      expect(stateUpdated.state.currentSentenceIndex, equals(2));
      expect(stateUpdated.state.currentSentenceText, equals('Sentence three?'));

      // 5. Utterance completion at end marks completed
      toWorkerPort.send(const PlayCommand());
      await waitUntil(
        () => events.any((e) => e is SpeakChunkEvent && e.sentenceIndex == 2),
      );
      toWorkerPort.send(const UtteranceCompletedCommand());
      await waitUntil(
        () => events.any(
          (e) =>
              e is StateUpdatedEvent &&
              e.state.playbackState == TtsPlaybackState.completed,
        ),
      );

      final finalState = events.whereType<StateUpdatedEvent>().last;
      expect(
        finalState.state.playbackState,
        equals(TtsPlaybackState.completed),
      );

      await subscription.cancel();
    });

    test('sentence transition updates state strictly at sentence level', () async {
      final stateEvents = <StateUpdatedEvent>[];
      final speakEvents = <SpeakChunkEvent>[];
      final subscription = broadcastController.stream.listen((message) {
        if (message is StateUpdatedEvent) {
          stateEvents.add(message);
        } else if (message is SpeakChunkEvent) {
          speakEvents.add(message);
        }
      });

      const mockVoice = TtsVoiceModel(
        id: 'test-mock-voice',
        name: 'Mock Test Voice',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );
      toWorkerPort.send(const ConfigureVoiceCommand(voice: mockVoice));
      await waitUntil(
        () => stateEvents.any((e) => e.state.hasInstalledModels),
      );

      const sampleText = 'First sentence. Second sentence.';
      toWorkerPort.send(const LoadTextCommand(sampleText));
      await waitUntil(
        () => stateEvents.any((e) => e.state.totalSentences == 2),
      );

      toWorkerPort.send(const PlayCommand());
      await waitUntil(() => speakEvents.any((e) => e.sentenceIndex == 0));
      toWorkerPort.send(const UtteranceCompletedCommand());

      await waitUntil(
        () => stateEvents.any((e) => e.state.currentSentenceIndex == 1),
      );

      final second = stateEvents.lastWhere(
        (e) => e.state.currentSentenceIndex == 1,
      );
      expect(second.state.currentSentenceText, equals('Second sentence.'));
      await subscription.cancel();
    });

    test('deduplicates back-to-back ConfigureVoiceCommand for same voice and engine', () async {
      const mockVoice = TtsVoiceModel(
        id: 'mock-v1',
        name: 'Mock Voice',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );

      final stateEvents = <StateUpdatedEvent>[];
      final subscription = broadcastController.stream.listen((message) {
        if (message is StateUpdatedEvent) {
          stateEvents.add(message);
        }
      });

      // Send identical voice config twice back-to-back followed by a FIFO sentinel
      toWorkerPort.send(const ConfigureVoiceCommand(voice: mockVoice));
      toWorkerPort.send(const ConfigureVoiceCommand(voice: mockVoice));
      toWorkerPort.send(const LoadTextCommand('Sentinel sentence.'));

      // Once the FIFO sentinel is processed, both preceding voice commands have completed
      await waitUntil(
        () => stateEvents.any(
          (e) => e.state.currentSentenceText == 'Sentinel sentence.',
        ),
      );

      // Should only configure once (exclude the sentinel LoadTextCommand event)
      final voiceConfigEvents = stateEvents.where(
        (e) =>
            e.state.activeVoice?.id == 'mock-v1' &&
            e.state.currentSentenceText != 'Sentinel sentence.',
      );
      expect(voiceConfigEvents.length, equals(1));

      await subscription.cancel();
    });

    test('LoadChunksCommand propagates ReadingAnchor and lookahead buffers up to kLookaheadDepth', () async {
      const mockVoice = TtsVoiceModel(
        id: 'mock-v2',
        name: 'Mock Voice 2',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );

      final prebufferedIndices = <int>[];
      final playedIndices = <int>[];
      final stateCompleter = Completer<TtsState>();

      final subscription = broadcastController.stream.listen((message) {
        if (message is StateUpdatedEvent &&
            message.state.totalSentences == 5 &&
            !stateCompleter.isCompleted) {
          stateCompleter.complete(message.state);
        } else if (message is PlayAudioBytesEvent) {
          playedIndices.add(message.sentenceIndex);
        } else if (message is PrebufferedAudioBytesEvent) {
          prebufferedIndices.add(message.sentenceIndex);
        }
      });

      final chunks = List.generate(
        5,
        (i) => SentenceChunk(
          index: i,
          text: 'Sentence $i.',
          charStart: i * 12,
          charEnd: (i + 1) * 12 - 1,
          words: ['Sentence', '$i.'],
          startAnchor: ReadingAnchor(
            chapterIndex: 1,
            paragraphIndex: 0,
            charOffset: i * 12,
          ),
          endAnchor: ReadingAnchor(
            chapterIndex: 1,
            paragraphIndex: 0,
            charOffset: (i + 1) * 12 - 1,
          ),
        ),
      );

      toWorkerPort.send(const ConfigureVoiceCommand(voice: mockVoice));
      toWorkerPort.send(LoadChunksCommand(chunks, startSentenceIndex: 1));

      final loadedState = await stateCompleter.future;
      expect(loadedState.currentSentenceIndex, equals(1));
      expect(
        loadedState.currentSentenceStartAnchor,
        const ReadingAnchor(chapterIndex: 1, paragraphIndex: 0, charOffset: 12),
      );

      toWorkerPort.send(const PlayCommand());
      final expectedLookahead = List.generate(
        TtsIsolateWorker.defaultLookaheadDepth,
        (i) => 2 + i,
      );
      await waitUntil(
        () =>
            playedIndices.contains(1) &&
            expectedLookahead.every(prebufferedIndices.contains),
      );

      expect(playedIndices, contains(1));
      expect(prebufferedIndices, containsAll(expectedLookahead));

      // Seek invalidates lookahead and starts cleanly at target index
      prebufferedIndices.clear();
      playedIndices.clear();
      toWorkerPort.send(const SeekSentenceCommand(0));
      await waitUntil(() => playedIndices.contains(0));
      expect(playedIndices, contains(0));

      await subscription.cancel();
    });

    test('adaptive lookahead depth 1 buffers only 1 sentence ahead', () async {
      final lowCorePort = ReceivePort();
      final lowCoreStream = StreamController<dynamic>.broadcast();
      lowCorePort.listen(lowCoreStream.add);

      final readyCompleter = Completer<SendPort>();
      final prebufferedIndices = <int>[];
      final playedIndices = <int>[];

      lowCoreStream.stream.listen((message) {
        if (message is IsolateReadyEvent && !readyCompleter.isCompleted) {
          readyCompleter.complete(message.isolateSendPort);
        } else if (message is PlayAudioBytesEvent) {
          playedIndices.add(message.sentenceIndex);
        } else if (message is PrebufferedAudioBytesEvent) {
          prebufferedIndices.add(message.sentenceIndex);
        }
      });

      final lowCoreIsolate = await Isolate.spawn(
        TtsIsolateWorker.entryPointWithBridge(
          () => createEngineBridge(TtsEngineType.mock),
          lookaheadDepth: 1,
        ),
        lowCorePort.sendPort,
      );
      addTearDown(() {
        lowCoreIsolate.kill(priority: Isolate.immediate);
        lowCorePort.close();
        lowCoreStream.close();
      });

      final toLowCore = await readyCompleter.future;
      const mockVoice = TtsVoiceModel(
        id: 'mock-low-core',
        name: 'Mock Low Core',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );
      final chunks = List.generate(
        5,
        (i) => SentenceChunk(
          index: i,
          text: 'Sentence $i.',
          charStart: i * 12,
          charEnd: (i + 1) * 12 - 1,
          words: ['Sentence', '$i.'],
        ),
      );

      toLowCore.send(const ConfigureVoiceCommand(voice: mockVoice));
      toLowCore.send(LoadChunksCommand(chunks, startSentenceIndex: 1));
      toLowCore.send(const PlayCommand());
      await waitUntil(
        () => playedIndices.contains(1) && prebufferedIndices.contains(2),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(playedIndices, equals([1]));
      expect(prebufferedIndices, equals([2]));
    });

    test('PlayAudioBytesEvent and PrebufferedAudioBytesEvent memoize TransferableTypedData across repeated reads', () async {
      final raw = Uint8List.fromList([0x52, 0x49, 0x46, 0x46, 1, 2, 3, 4]);
      final playEvent = PlayAudioBytesEvent(
        sentenceIndex: 0,
        transferableWav: TransferableTypedData.fromList([raw]),
        durationMs: 120,
      );
      final firstRead = playEvent.materializeWavBytes();
      final secondRead = playEvent.wavBytes;
      final thirdRead = playEvent.materializeWavBytes();
      expect(firstRead, equals(raw));
      expect(identical(firstRead, secondRead), isTrue);
      expect(identical(firstRead, thirdRead), isTrue);

      final preEvent = PrebufferedAudioBytesEvent(
        sentenceIndex: 1,
        transferableWav: TransferableTypedData.fromList([raw]),
        durationMs: 120,
      );
      final preFirst = preEvent.wavBytes;
      final preSecond = preEvent.materializeWavBytes();
      expect(preFirst, equals(raw));
      expect(identical(preFirst, preSecond), isTrue);
    });

    test('idle session unload disposes engine after StopCommand and transparently reloads on next PlayCommand', () async {
      final workerPort = ReceivePort();
      final workerStream = StreamController<dynamic>.broadcast();
      workerPort.listen(workerStream.add);
      final spyPort = ReceivePort();
      final spyEvents = <String>[];
      spyPort.listen((msg) {
        if (msg is String) spyEvents.add(msg);
      });

      final readyCompleter = Completer<SendPort>();
      final playedEvents = <PlayAudioBytesEvent>[];
      workerStream.stream.listen((message) {
        if (message is IsolateReadyEvent && !readyCompleter.isCompleted) {
          readyCompleter.complete(message.isolateSendPort);
        } else if (message is PlayAudioBytesEvent) {
          playedEvents.add(message);
        }
      });

      final idleIsolate = await Isolate.spawn(
        _spyIdleEntryPoint(spyPort.sendPort, const Duration(milliseconds: 80)),
        workerPort.sendPort,
      );
      addTearDown(() {
        idleIsolate.kill(priority: Isolate.immediate);
        workerPort.close();
        workerStream.close();
        spyPort.close();
      });

      final port = await readyCompleter.future;
      const voice = TtsVoiceModel(
        id: 'spy-voice',
        name: 'Spy Voice',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );

      port.send(const ConfigureVoiceCommand(voice: voice));
      port.send(const LoadTextCommand('First sentence. Second sentence.'));
      port.send(const PlayCommand());

      await waitUntil(() => playedEvents.length == 1);
      expect(playedEvents.first.materializeWavBytes(), isNotEmpty);
      expect(spyEvents.where((e) => e == 'init').length, equals(1));
      expect(spyEvents.where((e) => e == 'dispose').length, equals(0));

      // Stop playback -> idle timer triggers session unload
      port.send(const StopCommand());
      await waitUntil(() => spyEvents.where((e) => e == 'dispose').length == 1);

      // Next PlayCommand transparently re-initializes the bridge and plays
      port.send(const PlayCommand());
      await waitUntil(() => playedEvents.length == 2);
      expect(spyEvents.where((e) => e == 'init').length, equals(2));
      expect(playedEvents.last.wavBytes, isNotEmpty);
    });

    test('idle session unload triggers after completed, does NOT trigger while paused, and cancels on new command', () async {
      final workerPort = ReceivePort();
      final workerStream = StreamController<dynamic>.broadcast();
      workerPort.listen(workerStream.add);
      final spyPort = ReceivePort();
      final spyEvents = <String>[];
      spyPort.listen((msg) {
        if (msg is String) spyEvents.add(msg);
      });

      final readyCompleter = Completer<SendPort>();
      var playCount = 0;
      TtsPlaybackState latestState = TtsPlaybackState.stopped;
      workerStream.stream.listen((message) {
        if (message is IsolateReadyEvent && !readyCompleter.isCompleted) {
          readyCompleter.complete(message.isolateSendPort);
        } else if (message is PlayAudioBytesEvent) {
          playCount++;
        } else if (message is StateUpdatedEvent) {
          latestState = message.state.playbackState;
        }
      });

      final idleIsolate = await Isolate.spawn(
        _spyIdleEntryPoint(spyPort.sendPort, const Duration(milliseconds: 100)),
        workerPort.sendPort,
      );
      addTearDown(() {
        idleIsolate.kill(priority: Isolate.immediate);
        workerPort.close();
        workerStream.close();
        spyPort.close();
      });

      final port = await readyCompleter.future;
      const voice = TtsVoiceModel(
        id: 'spy-voice-2',
        name: 'Spy Voice 2',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );

      port.send(const ConfigureVoiceCommand(voice: voice));
      port.send(const LoadTextCommand('Only one sentence.'));
      port.send(const PlayCommand());
      await waitUntil(() => playCount == 1);

      // 1) While paused, idle unload MUST NOT fire even past timeout
      port.send(const PauseCommand());
      await waitUntil(() => latestState == TtsPlaybackState.paused);
      await Future<void>.delayed(const Duration(milliseconds: 180));
      expect(spyEvents.where((e) => e == 'dispose').length, equals(0));

      // 2) Stop starts idle timer, but a new LoadTextCommand before timeout cancels it
      port.send(const StopCommand());
      await waitUntil(() => latestState == TtsPlaybackState.stopped);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      port.send(const LoadTextCommand('Fresh sentence after cancel.'));
      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(spyEvents.where((e) => e == 'dispose').length, equals(0));

      // 3) Reaching completed triggers idle session unload after timeout
      port.send(const PlayCommand());
      await waitUntil(() => playCount == 2);
      port.send(const UtteranceCompletedCommand(nextIndex: 1));
      await waitUntil(() => latestState == TtsPlaybackState.completed);
      await waitUntil(() => spyEvents.where((e) => e == 'dispose').length == 1);
    });
  });
}
