import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:protocol/protocol.dart';
import 'package:storage/storage.dart';
Future<void> main(List<String> args) async {
  final token=TimeoutCancellationToken(const Duration(minutes:3));
  if(args.contains('--wait')) {stdout.writeln('Ready for isolated VM reload.');await stdin.first.asCancellable(token);}
  final temp=Directory.systemTemp.createTempSync('happen-source-tape-');
  var writer=await startStore(temp.path,'source-tape');
  try {
    final operations=const LineSplitter().convert(File(args.first).readAsStringSync()).map((line)=>jsonObject(jsonDecode(line))).toList();
    for(final operation in operations) {
      await callIsolate(writer.port,operation['method'] as String,jsonObject(operation['params']),cancellation:token);
    }
    final before=await callIsolate(writer.port,'context',{},cancellation:token);
    await writer.close();writer=await startStore(temp.path,'source-tape',create:false);
    final after=await callIsolate(writer.port,'context',{},cancellation:token);
    if(jsonEncode(before) != jsonEncode(after))throw StateError('Context changed after reopen');
    stdout.writeln(jsonEncode({'correctnessReplay':'passed','operations':operations.length,
      'modelSha256':sha256.convert(utf8.encode(jsonEncode((before as Map)['input']))).toString()}));
  } finally {
    await writer.close();token.cancel();temp.deleteSync(recursive:true);
  }
}
