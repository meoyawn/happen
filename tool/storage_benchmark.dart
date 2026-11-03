import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:protocol/protocol.dart';
import 'package:storage/storage.dart';
import 'package:telemetry/telemetry.dart';

Future<void> main(List<String> args) async {
  final cancellation=TimeoutCancellationToken(const Duration(minutes:5));
  final signals=[ProcessSignal.sigint,ProcessSignal.sigterm].map((signal)=>signal.watch().listen((_)=>cancellation.cancel())).toList();
  try {
    if(args.contains('--wait')) {
      stdout.writeln('Ready for isolated VM reload.');await stdin.first.asCancellable(cancellation);
    }
    final tape=args[0],id=args[1],output=args[2];
    Directory(output).createSync(recursive:true);
    final traces=await TraceStore.open('$output/telemetry.sqlite',cancellation:cancellation);
    final operations=const LineSplitter().convert(File(tape).readAsStringSync()).map((line)=>jsonObject(jsonDecode(line))).toList();
    final clock=Stopwatch()..start();
    Json? validation;
    await withTrace(TraceContext(sink:traces.sink,service:'cli',session:id),() async {
      var writer=await startStore(output,id);
      final counts=<String,int>{};
      try {
        for(final operation in operations) {
          cancellation.throwIfCancelled();
          final method=operation['method'] as String;
          counts.update(method,(n)=>n+1,ifAbsent:()=>1);
          await callIsolate(writer.port,method,jsonObject(operation['params']),cancellation:cancellation);
        }
        final snapshot=await traceAsync('benchmark.context',()=>callIsolate(writer.port,'context',{},cancellation:cancellation),category:'benchmark');
        await writer.close();
        writer=await startStore(output,id,create:false);
        final reopened=await traceAsync('benchmark.reopen',()=>callIsolate(writer.port,'context',{},cancellation:cancellation),category:'benchmark');
        if(jsonEncode(snapshot) != jsonEncode(reopened))throw StateError('Context or accounting changed after reopen');
        validation={'operations':counts,'tapeSha256':sha256.convert(File(tape).readAsBytesSync()).toString(),
          'modelSha256':sha256.convert(utf8.encode(jsonEncode((snapshot as Map)['input']))).toString(),
          'modelItems':((snapshot)['input'] as List).length,'sourceThrough':snapshot['sourceThrough'],
          'elapsedMs':clock.elapsedMilliseconds,'reopen':'passed'};
      } finally {await writer.close();}
    });
    final events=<Json>[];
    var after=0;int? through;
    while(true) {
      final page=await traces.page(id,after:after,through:through,cancellation:cancellation);
      through ??= page['through'] as int;events.addAll((page['events'] as List).map(jsonObject));
      if(page['done'] == true)break;after=page['after'] as int;
    }
    File('$output/trace.json').writeAsStringSync(jsonEncode({'traceEvents':traceExportEvents(events).toList(),'displayTimeUnit':'ms'}));
    await traces.close();
    File('$output/validation.json').writeAsStringSync(const JsonEncoder.withIndent('  ').convert(validation));
    stdout.writeln(jsonEncode(validation));
  } finally {
    cancellation.cancel();for(final signal in signals){await signal.cancel();}
  }
}
