// Adapted from pi 35dfa757 packages/durable/src/testing/storage-conformance.ts.
// Run against the production SQLite backend, using files and independent readers.
import 'dart:convert';
import 'dart:io';

import 'package:protocol/protocol.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:storage/src/durable.dart';
import 'package:telemetry/telemetry.dart';
import 'package:test/test.dart';

void main() {
  late Directory temp;
  late DurableSqlite store;
  late String path;
  setUp(() {
    temp = Directory.systemTemp.createTempSync('happen-pi-contract-');
    path = '${temp.path}/history.sqlite';
    store = DurableSqlite(openTracedDatabase(path));
    store.db.execute('PRAGMA journal_mode=WAL');
    store.db.execute('PRAGMA synchronous=NORMAL');
  });
  tearDown(() {
    if (!store.closed) store.close();
    temp.deleteSync(recursive:true);
  });
  Json table(String type,Json value) => {'type':type,'value':value};
  Json entry(int id,{int conversation = 1,Json data = const {}}) =>
      table('entry',{'id':id,'conversationId':conversation,'kind':'message','data':data});
  Json task(int id,{String status = 'pending',Json extra = const {}}) => table('task',{
    'id':id,'conversationId':1,'kind':'test.task','version':1,'input':{'value':id},
    'state':{'status':status,'checkpoint':{'phase':'ready'}},'background':false,'abortRequested':false,...extra});
  int commit(List<Json> writes) {
    final result = store.commit([writes]);
    if (result.containsKey('refused')) throw StateError(result['refused'] as String);
    return (result['seqs'] as List<int>).single;
  }
  void root() { commit([table('conversation',{'id':1})]); }
  Json create(int id,{String kind = 'notes',Json scope = const {'kind':'conversation','conversationId':1},
      String? key,String history = 'rewindable',Json value = const {'count':1},int version = 1}) => {
    'type':'document.create','record':{'id':id,'kind':kind,'scope':scope,
      if(key != null)'key':key,'history':history,'fork':'asOf'},
    'content':{'kind':'base','version':version,'value':value},
  };
  Json delta(int id,List ops,{int version = 1}) =>
      {'type':'document.change','id':id,'content':{'kind':'delta','version':version,'ops':ops}};
  Json retire(int id) => {'type':'document.retire','id':id};
  Json base(int id,Json value,{int version = 1}) =>
      {'type':'document.change','id':id,'content':{'kind':'base','version':version,'value':value}};
  Json refused(List<Json> writes) {
    final result=store.commit([writes]); expect(result['stored'],0); expect(result['refused'],isNotNull); return result;
  }
  List<int> ids(Json page) => (page['items'] as List).map((v)=>v['id'] as int).toList();

  test('reserves ID 1 for the immutable root conversation',() {
    expect(store.mintId(),2); root();
    expect(store.record('conversations',1),{'id':1});
    expect(refused([table('conversation',{'id':1})])['refused'],contains('already belongs to conversation'));
  });
  test('receives a durable commit once before resolving, and never a refused one',() {
    root();
    final reader=sqlite3.open(path,mode:OpenMode.readOnly), receipts=<int>[];
    try {
      store.commit([[entry(2)]],receive:(i,seq) {
        expect(i,0); receipts.add(seq);
        expect(reader.select('SELECT commit_seq FROM entries WHERE id IS 2').single['commit_seq'],seq);
      });
      store.commit([[entry(2)]],receive:(_,_)=>fail('Refusal published'));
      expect(receipts,hasLength(1));
    } finally {reader.close();}
  });
  test('commits mixed table writes atomically and rolls all of them back on failure',() {
    root(); commit([entry(2),task(3),table('submission',{'id':4,'conversationId':1,'status':'placed','type':'input','entry':2})]);
    store.db.execute("CREATE TRIGGER broken BEFORE INSERT ON entries WHEN NEW.id IS 6 BEGIN SELECT RAISE(ABORT,'disk fault'); END");
    expect(()=>store.commit([[task(3,status:'running'),entry(5)],[entry(6)]]),throwsA(anything));
    expect(store.record('entries',5),isNull);
    expect(store.record('tasks',3)?['state']['status'],'pending');
    expect(store.record('submissions',4)?['entry'],2);
  });
  test('detaches retained writes and every returned record',() {
    root(); final data=<String,dynamic>{'items':['a']}; commit([entry(2,data:data)]);
    (data['items'] as List).add('mutation');
    final read=store.record('entries',2)!; read['data']['items'].add('read mutation');
    expect(store.record('entries',2)?['data'],{'items':['a']});
  });
  test('detaches prototype-like JSON keys without changing object contents',() {
    root(); final data=jsonObject(jsonDecode('{"__proto__":{"x":1},"constructor":"kept","prototype":[2]}'));
    commit([entry(2,data:data)]); expect(store.record('entries',2)?['data'],data);
  });
  test('indexes entries committed out of ID order',() {
    root(); commit([entry(8),entry(2),entry(5)]);
    expect(ids(store.scan('entries',query:{'conversationId':1})),[8,5,2]);
  });
  test('continues an entry cursor below its last item after a newer commit',() {
    root(); commit([entry(2),entry(3),entry(4)]);
    final page=store.scan('entries',limit:2); commit([entry(5)]);
    expect(ids(store.scan('entries',cursor:page['cursor'] as String,limit:2)),[2]);
  });
  test('paginates conversations by opaque cursor in ascending ID order',() {
    root(); commit([table('conversation',{'id':5}),table('conversation',{'id':3})]);
    final page=store.scan('conversations',limit:2);
    expect(ids(page),[1,3]); expect(ids(store.scan('conversations',cursor:page['cursor'] as String)),[5]);
  });
  test('filters and pages conversations by durable owner edges',() {
    root(); commit([for(final id in [2,3,4])table('conversation',{'id':id,'owner':{'conversationId':1,'taskId':id.isEven ? 10:11}})]);
    expect(ids(store.scan('conversations',query:{'ownerConversationId':1,'ownerTaskId':10})),[2,4]);
  });
  test('scans deep fork history newest-first through every ancestor cap',() {
    root(); commit([entry(2),entry(3),entry(4)]);
    commit([table('conversation',{'id':5,'parent':{'conversationId':1,'at':3}}),entry(6,conversation:5),entry(7,conversation:5)]);
    commit([table('conversation',{'id':8,'parent':{'conversationId':5,'at':6}}),entry(9,conversation:8)]);
    expect(store.history(8).map((v)=>v['id']),[9,6,3,2]);
  });
  test('scans tables in either ID order and continues a cursor in its order',() {
    root(); commit([task(2),task(3),task(4)]);
    final page=store.scan('tasks',query:{'order':'descending'},limit:2);
    expect(ids(page),[4,3]);
    expect(ids(store.scan('tasks',query:{'order':'ascending'},cursor:page['cursor'] as String)),[2]);
  });
  test('replaces complete task records and pages filtered task scans',() {
    root(); commit([task(2,extra:{'memos':{'old':true}}),task(3)]);
    commit([task(2,status:'running')]);
    expect(store.record('tasks',2)?.containsKey('memos'),false);
    expect(ids(store.scan('tasks',query:{'status':'running'})),[2]);
    expect(ids(store.scan('tasks',query:{'status':'pending'})),[3]);
  });
  test('stores owners and scans waiting and completing tasks by status',() {
    root(); commit([task(2,status:'waiting',extra:{'owner':{'conversationId':1,'taskId':7}}),task(3,status:'completing')]);
    expect(store.record('tasks',2)?['owner'],{'conversationId':1,'taskId':7});
    expect(ids(store.scan('tasks',query:{'status':'waiting'})),[2]);
    expect(ids(store.scan('tasks',query:{'status':'completing'})),[3]);
  });
  test('stores and scans sleeping tasks by status',() {
    root(); commit([task(2,status:'sleeping')]);
    expect(ids(store.scan('tasks',query:{'status':'sleeping'})),[2]);
  });
  test('indexes request IDs per conversation and replaces complete submission records',() {
    root(); commit([table('submission',{'id':2,'conversationId':1,'requestId':'r','status':'queued','type':'input','input':{'text':'hello'}})]);
    commit([table('submission',{'id':2,'conversationId':1,'requestId':'new','status':'done','type':'input','entry':3})]);
    expect(ids(store.scan('submissions',query:{'conversationId':1,'requestId':'r'})),isEmpty);
    expect(ids(store.scan('submissions',query:{'requestId':'new'})),[2]);
    expect(store.record('submissions',2)?.containsKey('input'),false);
  });
  for(final type in ['write','continue']) {
    test('stores $type submissions without input-only lifecycle states',() {
      root(); commit([table('submission',{'id':2,'conversationId':1,'type':type,'status':'done'})]);
      expect(store.record('submissions',2),{'id':2,'conversationId':1,'type':type,'status':'done'});
    });
  }
  test('reconstructs rewindable documents and preserves half-open incarnations',() {
    root(); final created=commit([create(2,value:{'items':['a'],'nested':{'count':1}})]);
    final changed=commit([delta(2,[['p',['items'],1,0,['b']],['s',['nested','count'],2]])]);
    expect(store.document(2,at:created)?['value'],{'items':['a'],'nested':{'count':1}});
    expect(store.document(2,at:changed)?['value'],{'items':['a','b'],'nested':{'count':2}});
    final replaced=commit([create(3,value:{'count':8}),retire(2)]);
    expect(store.document(2,at:replaced),isNull);
    expect(store.findDocument({'kind':'notes','scope':{'kind':'conversation','conversationId':1}},at:changed)?['id'],2);
    expect(store.findDocument({'kind':'notes','scope':{'kind':'conversation','conversationId':1}},at:replaced)?['id'],3);
  });
  test('streams long document tails across root replacement deltas',() {
    root(); commit([create(2,value:{'text':''})]);
    for(var i=0;i<40;i++) {commit([delta(2,[['a',['text'],'x']])]);}
    commit([delta(2,[['r',{'text':'reset'}]])]);
    commit([delta(2,[['a',['text'],'!']])]);
    expect(store.document(2)?['value'],{'text':'reset!'});
    expect(store.document(2)?['deltasSinceBase'],42);
  });
  test('copies stored document bases independently and rejects ambiguous sources',() {
    root(); final at=commit([create(2)]);
    commit([delta(2,[['s',['count'],2]])]);
    final copy={'type':'document.copy','record':{'id':3,'kind':'notes','scope':{'kind':'conversation','conversationId':5},'history':'rewindable','fork':'asOf'},'source':{'id':2,'at':at}};
    commit([copy]); commit([base(2,{'count':99})]);
    expect(store.document(3)?['value'],{'count':1});
    refused([{...copy,'record':{...jsonObject(copy['record']),'id':4}},delta(2,[['s',['count'],3]])]);
    expect(store.document(4),isNull);
  });
  test('uses bases for version transitions and rejects historical reads of current-only documents',() {
    root(); commit([create(2,scope:{'kind':'session'},history:'latest')]);
    commit([delta(2,[['s',['count'],2]])]); final at=commit([base(2,{'count':3},version:2)]);
    expect(()=>store.document(2,at:at),throwsA(isA<DurableRefusal>()));
    refused([delta(2,[['s',['count'],4]])]);
    expect(store.document(2)?['value'],{'count':3});
    expect(store.db.select('SELECT * FROM document_revisions WHERE document_id IS 2'),hasLength(1));
  });
  test('indexes logical addresses and exact-scope scans independently',() {
    root(); commit([create(2,key:'a'),create(3,key:'b'),create(4,scope:{'kind':'task','taskId':8})]);
    expect(ids(store.scan('documents',query:{'scope':{'kind':'conversation','conversationId':1}})),[2,3]);
    expect(store.findDocument({'kind':'notes','scope':{'kind':'conversation','conversationId':1},'key':'b'})?['id'],3);
    expect(ids(store.scan('documents',query:{'scope':{'kind':'task','taskId':8}})),[4]);
  });
  test('keeps document lifecycle failures atomic and gives create-plus-retire an empty lifetime',() {
    root(); commit([create(2)]); refused([create(3),delta(2,[])]);
    expect(store.document(2)?['value'],{'count':1}); expect(store.document(3),isNull);
    final at=commit([create(4,key:'empty'),retire(4)]);
    expect(store.document(4),isNull); expect(store.document(4,at:at),isNull);
  });
  test('refuses a creation and a change of one document in one commit, in either order',() {
    root();
    for(final reverse in [false,true]) {
      final writes=[create(2),delta(2,[])]; refused(reverse ? writes.reversed.toList():writes);
      expect(store.record('documents',2),isNull);
    }
  });
  test('rolls back record tables and secondary indexes when a document command fails',() {
    root(); commit([task(2),create(3)]);
    refused([task(2,status:'running'),entry(4),delta(3,[],version:2)]);
    expect(store.record('entries',4),isNull);
    expect(ids(store.scan('tasks',query:{'status':'pending'})),[2]);
    expect(ids(store.scan('tasks',query:{'status':'running'})),isEmpty);
  });
  test('keeps indexed string identities lossless',() {
    root();
    final values=['a\u0000b','a','é','e\u0301','"quoted"','\\escaped','__proto__'];
    commit([for(final (i,value) in values.indexed)task(i+2,extra:{'kind':value})]);
    for(final (i,value) in values.indexed) {
      expect(ids(store.scan('tasks',query:{'kind':value})),[i+2]);
    }
  });
  test('keeps one global record ID namespace and rejects exhausted ID minting',() {
    root(); commit([entry(100)]); expect(store.mintId(),101);
    refused([task(100)]);
    commit([entry(9007199254740991)]);
    expect(store.mintId,throwsStateError); expect(store.mintId,throwsStateError);
  });
  test('commits batches in order, each with its seq, checked against earlier ones',() {
    root(); final receipts=<int>[];
    final result=store.commit([[entry(2),create(3)],[delta(3,[['s',['count'],2]])],[entry(4)]],
      receive:(i,seq) {
        expect(i,receipts.length); receipts.add(seq);
        expect(store.record('entries',4),isNotNull);
      });
    expect(result['stored'],3); expect(receipts,[2,3,4]); expect(store.document(3)?['value'],{'count':2});
  });
  test('stores batches before the first one refused, and none after it',() {
    root(); final receipts=<int>[];
    final result=store.commit([[entry(2)],[task(3),entry(2)],[entry(4)]],receive:(i,_)=>receipts.add(i));
    expect(result['stored'],1); expect(receipts,[0]); expect(store.record('tasks',3),isNull); expect(store.record('entries',4),isNull);
    commit([entry(4)]);
  });
  test('refuses a later batch its malformed actions fail, keeping batches before it',() {
    root(); commit([create(2)]);
    final result=store.commit([[entry(3)],[entry(4),retire(2),retire(2)],[entry(5)]]);
    expect(result['stored'],1); expect(store.record('entries',3),isNotNull);
    expect(store.record('entries',4),isNull); expect(store.document(2)?['value'],{'count':1});
  });
  test('resolves a batched copy against the state earlier batches left',() {
    root(); commit([create(2)]);
    final result=store.commit([[delta(2,[['s',['count'],2]])],[{
      'type':'document.copy','record':{'id':3,'kind':'notes','scope':{'kind':'conversation','conversationId':5},'history':'rewindable','fork':'asOf'},
      'source':{'id':2,'at':'current'},
    }]]);
    expect(result['stored'],2); expect(store.document(3)?['value'],{'count':2});
  });
  test('preserves committed records and sequence allocation on reopen',() {
    root(); commit([entry(5),task(8),create(9)]);
    store.close(); store=DurableSqlite(openTracedDatabase(path));
    expect(store.mintId(),10); expect(store.record('entries',5),isNotNull); expect(store.document(9)?['value'],{'count':1});
  });
  test('rejects every operation after close',() {
    store.close();
    for(final operation in [()=>store.mintId(),()=>store.record('entries',2),()=>store.commit([]),
      ()=>store.document(2),()=>store.findDocument({'kind':'x','scope':{'kind':'session'}}),()=>store.scan('tasks'),()=>store.history(1)]) {
      expect(operation,throwsStateError);
    }
  });
}
