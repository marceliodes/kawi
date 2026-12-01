import 'dart:async';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/features/reader/models/reading_anchor.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/services/tts_engine_bridge.dart';
import 'package:kawi/features/tts/services/tts_isolate_worker.dart';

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

    test(
      'zero-model safeguard: play without voice emits TtsErrorEvent',
      () async {
        toWorkerPort.send(const LoadTextCommand('Test sentence.'));
        await Future<void>.delayed(const Duration(milliseconds: 50));

        final errorCompleter = Completer<TtsErrorEvent>();
        final sub = broadcastController.stream.listen((msg) {
          if (msg is TtsErrorEvent && !errorCompleter.isCompleted) {
            errorCompleter.complete(msg);
          }
        });

        toWorkerPort.send(const PlayCommand());
        final error = await errorCompleter.future;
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
      await Future<void>.delayed(const Duration(milliseconds: 30));
      toWorkerPort.send(const UtteranceCompletedCommand());
      while (!events.any(
        (e) =>
            e is StateUpdatedEvent &&
            e.state.playbackState == TtsPlaybackState.completed,
      )) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      final finalState = events.whereType<StateUpdatedEvent>().last;
      expect(
        finalState.state.playbackState,
        equals(TtsPlaybackState.completed),
      );

      await subscription.cancel();
    });

    test('sentence transition updates state strictly at sentence level', () async {
      const sampleText = 'First sentence. Second sentence.';
      toWorkerPort.send(const LoadTextCommand(sampleText));
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final stateEvents = <StateUpdatedEvent>[];
      final subscription = broadcastController.stream.listen((message) {
        if (message is StateUpdatedEvent) {
          stateEvents.add(message);
        }
      });

      toWorkerPort.send(const PlayCommand());
      await Future<void>.delayed(const Duration(milliseconds: 30));
      toWorkerPort.send(const UtteranceCompletedCommand());

      while (!stateEvents.any((e) => e.state.currentSentenceIndex == 1)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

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

      // Send identical voice config twice back-to-back
      toWorkerPort.send(const ConfigureVoiceCommand(voice: mockVoice));
      toWorkerPort.send(const ConfigureVoiceCommand(voice: mockVoice));

      // Wait for isolate processing
      await Future<void>.delayed(const Duration(milliseconds: 150));

      // Should only configure once
      expect(
        stateEvents.where((e) => e.state.activeVoice?.id == 'mock-v1').length,
        equals(1),
      );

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
      await Future<void>.delayed(const Duration(milliseconds: 250));

      expect(playedIndices, contains(1));
      final expectedLookahead = List.generate(
        TtsIsolateWorker.defaultLookaheadDepth,
        (i) => 2 + i,
      );
      expect(prebufferedIndices, containsAll(expectedLookahead));

      // Seek invalidates lookahead and starts cleanly at target index
      prebufferedIndices.clear();
      playedIndices.clear();
      toWorkerPort.send(const SeekSentenceCommand(0));
      await Future<void>.delayed(const Duration(milliseconds: 200));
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
      await Future<void>.delayed(const Duration(milliseconds: 250));

      expect(playedIndices, equals([1]));
      expect(prebufferedIndices, equals([2]));
    });
  });
}
