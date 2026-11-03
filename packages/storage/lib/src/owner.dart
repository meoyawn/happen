import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:protocol/protocol.dart';
import 'package:telemetry/telemetry.dart';
import '../storage.dart';
import 'session_reader.dart';

Future<IsolateOwner> startStore(String directory,String id,{bool create=true,bool inMemory=false,Json? fork}) =>
    IsolateOwner.start(_main,{'directory':directory,'task_id':id,'create':create,'in_memory':inMemory,'fork':fork},service:'storage');

Future<String> importHistory(String directory,String source,{String? operationId,required SendPort taskIds,
    required CancellationToken cancellation}) async => throw UnsupportedError('History import is outside this CLI storage experiment');

void _main(List<Object?> args) async {
  final config=jsonObject(args[1]);
  final store=TaskStore(config['directory'] as String,config['task_id'] as String,
    create:config['create'] == true,inMemory:config['in_memory'] == true);
  final capturePath=Platform.environment['HAPPEN_STORAGE_CAPTURE'];
  final capture=capturePath == null ? null:
    (File('$capturePath/${store.taskId}.jsonl')..parent.createSync(recursive:true)).openWrite();
  final port=ReceivePort(),queue=StreamController<Json>(),operations=<String,CancellationToken>{};
  final subscription=port.listen((raw) {
    final request=jsonObject(raw),reply=request['reply'] as SendPort?;
    if(request['method'] == 'cancel') {
      operations[request['params']['operation_id']]?.cancel();reply?.send({'result':null});return;
    }
    operations[request['operation_id'] as String]=CancellationToken();
    queue.add(request);
  });
  (args[0] as SendPort).send(port.sendPort);
  try {
    await for(final request in queue.stream) {
      final method=request['method'] as String,params=jsonObject(request['params']);
      final id=request['operation_id'] as String,token=operations[id]!;
      final reply=request['reply'] as SendPort?;
      if(method != 'close')capture?.writeln(jsonEncode({'method':method,'params':params}));
      await traceIncoming(request,() async {
        try {
          token.throwIfCancelled();
          final Object? result=switch(method) {
            'append'=>store.append(requiredString(params,'type'),jsonObject(params['data']),metadata:jsonObject(params['metadata'] ?? {})),
            'append_batch'=>store.appendBatch((params['events'] as List).map(jsonObject).toList(),metadata:jsonObject(params['metadata'] ?? {})),
            'metadata'=>store.metadata(requiredString(params,'key')),
            'context'=>store.modelSnapshot(),
            'tool_runtime.start'=>store.startToolRuntime(requiredString(params,'id')),
            'session.prepare'=>await store.prepareSession(cancellation:token),
            'session.inbox'=>store.inbox(),
            'session.inbox.cancel'=>store.discardSessionInbox(requiredString(params,'reason')),
            'session.inbox.update'=>store.changeSessionInbox(requiredString(params,'inboxID'),delivery:params['delivery'] as String?),
            'session.inbox.commit'=>store.commitSessionSteering((params['ids'] as List).cast<String>(),effort:requiredString(params,'effort'),reasoningUpdates:params['reasoningUpdates'] == true),
            'session.message.list' || 'session.event.list'=>readStoredSession(store.db,method,params),
            'kv.get' || 'kv.set' || 'kv.remove' || 'kv.scan'=>store.keyValue(method.substring(3),params),
            'close'=>null,
            _=>throw UnsupportedError('$method is outside this CLI storage experiment'),
          };
          reply?.send({'result':result});
        } catch(error) {
          traceError(error);reply?.send({'error':error.toString(),if(error is CancelledException)'code':'cancelled'});
        } finally {operations.remove(id);token.cancel();}
      },service:'storage');
      if(method == 'close')break;
    }
  } finally {
    await capture?.close();store.close();await subscription.cancel();port.close();unawaited(queue.close());
  }
}
