{******************************************************************************}
{                                                                              }
{  WalKey - Pluggable Key-Value Stores for Delphi                              }
{                                                                              }
{  Copyright (c) 2026 Paolo Rossi <dev@paolorossi.net>                         }
{                                                                              }
{  All rights reserved                                                         }
{  Licensed under the MIT license                                              }
{                                                                              }
{******************************************************************************}

/// <summary>
///   The memory store against the shared contract, plus the handful of things
///   that are its own: the entry count, the default clock and thread safety.
/// </summary>
unit WalKey.Tests.Stores.Memory;

interface

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.Threading,
  System.StrUtils,
  DUnitX.TestFramework,
  WalKey.Core, WalKey.Stores.Memory,
  WalKey.Tests.Conformance;

type
  [TestFixture]
  TKVMemoryStoreTests = class(TKVConformanceTests)
  private
    FMemory: TKVMemoryStore;
  protected
    function CreateStore(const AClock: TKVClock): IKeyValue; override;
  public
    [Test] procedure Count_CountsEveryCollection;
    [Test] procedure Count_StillCountsAnExpiredEntryUntilItIsTouched;
    [Test] procedure DefaultClock_IsUtcNow;
    [Test] procedure DefaultCollection_CanBeChanged;
    [Test] procedure DefaultCollection_Invalid_Raises;
    [Test] procedure PutMany_UsesOneClockReadForTheBatch;
    [Test] procedure ConcurrentWritesAndReads_DoNotCorruptTheStore;

    [Test] procedure SweepBatch_DefaultsToTheConstant;
    [Test] procedure SweepBatch_AWriteSweepsExpiredEntries;
    [Test] procedure SweepBatch_IsBoundedPerWrite;
    [Test] procedure SweepBatch_Zero_LeavesExpiryLazy;
    [Test] procedure SweepBatch_Negative_Raises;
    [Test] procedure SweepBatch_AnExpiredKeyCanBeWrittenAgain;

    [Test] procedure Cull_SkipsAnExpiryTheKeyNoLongerHas;
    [Test] procedure Cull_StaysCorrectAcrossAQueueRebuild;

    [Test] procedure MaxEntries_DefaultsToNoLimit;
    [Test] procedure MaxEntries_EvictsTheEntryClosestToExpiring;
    [Test] procedure MaxEntries_DropsExpiredEntriesBeforeLiveOnes;
    [Test] procedure MaxEntries_NeverEvictsAnEntryWithoutTTL;
    [Test] procedure MaxEntries_FullOfEntriesWithoutTTL_RaisesAndStoresNothing;
    [Test] procedure MaxEntries_OverwritingAKeyNeedsNoRoom;
    [Test] procedure MaxEntries_IgnoresAnExpiryTheKeyNoLongerHas;
    [Test] procedure MaxEntries_EvictionIsReportedToWatchers;
    [Test] procedure MaxEntries_CountsAcrossCollections;
    [Test] procedure MaxEntries_Negative_Raises;
    [Test] procedure MaxEntries_PutManyEvictsAsItGoes;
  end;

implementation

const
  VALUE_A = '{"name":"Alice"}';
  VALUE_B = '{"name":"Bob"}';

{ TKVMemoryStoreTests }

function TKVMemoryStoreTests.CreateStore(const AClock: TKVClock): IKeyValue;
begin
  FMemory := TKVMemoryStore.Create(AClock);
  Result := FMemory;
end;

procedure TKVMemoryStoreTests.Count_CountsEveryCollection;
begin
  Store.Put('a', VALUE_A, 'one');
  Store.Put('b', VALUE_A, 'one');
  Store.Put('a', VALUE_A, 'two');

  Assert.AreEqual(3, FMemory.Count);
end;

procedure TKVMemoryStoreTests.Count_StillCountsAnExpiredEntryUntilItIsTouched;
begin
  Store.Put('a', VALUE_A, '', 60);
  Advance(120);

  Assert.AreEqual(1, FMemory.Count, 'expiry is lazy: nothing swept it yet');
  Store.Get('a');
  Assert.AreEqual(0, FMemory.Count, 'the read that found it expired dropped it');
end;

procedure TKVMemoryStoreTests.DefaultClock_IsUtcNow;
var
  LStore: IKeyValue;
  LEntry: TKVEntry;
begin
  // No clock injected: the store must fall back to the wall clock, in UTC.
  LStore := TKVMemoryStore.Create;
  LStore.Put('a', VALUE_A);

  Assert.IsTrue(LStore.TryGetEntry('a', '', LEntry));
  Assert.AreEqual(Double(0), Double(LEntry.CreatedAt - TKVUtils.UtcNow), 1 / SecsPerDay);
end;

procedure TKVMemoryStoreTests.DefaultCollection_CanBeChanged;
begin
  FMemory.DefaultCollection := 'users';
  Store.Put('a', VALUE_A);

  Assert.AreEqual(VALUE_A, Store.Get('a', 'users'));
  Assert.AreEqual('', Store.Get('a', KV_DEFAULT_COLLECTION));
end;

procedure TKVMemoryStoreTests.DefaultCollection_Invalid_Raises;
begin
  Assert.WillRaise(
    procedure
    begin
      FMemory.DefaultCollection := '';
    end, EKVInvalidCollectionError);
end;

procedure TKVMemoryStoreTests.PutMany_UsesOneClockReadForTheBatch;
var
  LStore: IKeyValue;
  LCalls: Integer;
  LEntryA, LEntryB: TKVEntry;
  LBase: TDateTime;
begin
  LBase := EncodeDate(2026, 1, 1) + EncodeTime(12, 0, 0, 0);
  LCalls := 0;
  LStore := TKVMemoryStore.Create(
    function: TDateTime
    begin
      Inc(LCalls);
      Result := LBase + (LCalls / SecsPerDay);
    end);

  LStore.PutMany(['a', 'b'], [VALUE_A, VALUE_A]);

  Assert.AreEqual(1, LCalls, 'the whole batch reads the clock once');
  Assert.IsTrue(LStore.TryGetEntry('a', '', LEntryA));
  Assert.IsTrue(LStore.TryGetEntry('b', '', LEntryB));
  Assert.IsTrue(LEntryA.CreatedAt = LEntryB.CreatedAt, 'one instant for the batch');
end;

procedure TKVMemoryStoreTests.ConcurrentWritesAndReads_DoNotCorruptTheStore;
const
  WORKERS = 4;
  PER_WORKER = 500;
var
  LMismatches: Integer;
begin
  // Asserting inside a worker would raise on a pool thread, so failures are
  // counted and reported here.
  LMismatches := 0;

  TParallel.For(0, WORKERS - 1,
    procedure(AWorker: Integer)
    var
      LItem: Integer;
      LKey, LWritten, LRead: string;
    begin
      for LItem := 0 to PER_WORKER - 1 do
      begin
        LKey := Format('w%d-k%d', [AWorker, LItem]);
        LWritten := Format('{"w":%d,"i":%d}', [AWorker, LItem]);

        Store.Put(LKey, LWritten, 'shared');
        if not Store.TryGet(LKey, 'shared', LRead) or (LRead <> LWritten) then
          TInterlocked.Increment(LMismatches);
      end;
    end);

  Assert.AreEqual(0, LMismatches, 'every worker read back what it wrote');
  Assert.AreEqual(WORKERS * PER_WORKER, FMemory.Count);
end;

{ Sweeping on write }

procedure TKVMemoryStoreTests.SweepBatch_DefaultsToTheConstant;
begin
  Assert.AreEqual(KV_MEMORY_SWEEP_BATCH, FMemory.SweepBatch);
end;

procedure TKVMemoryStoreTests.SweepBatch_AWriteSweepsExpiredEntries;
begin
  Store.Put('a', VALUE_A, '', 60);
  Store.Put('b', VALUE_A, 'other', 60);
  Advance(120);

  Store.Put('c', VALUE_A);

  Assert.AreEqual(1, FMemory.Count, 'the write took both expired entries with it');
end;

procedure TKVMemoryStoreTests.SweepBatch_IsBoundedPerWrite;
var
  LIndex: Integer;
begin
  FMemory.SweepBatch := 2;
  for LIndex := 1 to 5 do
    Store.Put('k' + LIndex.ToString, VALUE_A, '', 60);
  Advance(120);

  Store.Put('x', VALUE_A);

  Assert.AreEqual(4, FMemory.Count, 'two of five swept, plus the one written');
end;

procedure TKVMemoryStoreTests.SweepBatch_Zero_LeavesExpiryLazy;
begin
  FMemory.SweepBatch := 0;
  Store.Put('a', VALUE_A, '', 60);
  Advance(120);

  Store.Put('b', VALUE_A);

  Assert.AreEqual(2, FMemory.Count, 'nothing swept: only a read or Cull drops it');
end;

procedure TKVMemoryStoreTests.SweepBatch_Negative_Raises;
begin
  Assert.WillRaise(
    procedure
    begin
      FMemory.SweepBatch := -1;
    end, EKVArgumentError);
end;

procedure TKVMemoryStoreTests.SweepBatch_AnExpiredKeyCanBeWrittenAgain;
begin
  // The sweep removes the very key being written, which then needs room like
  // any new one - in a store with room for exactly one entry.
  FMemory.MaxEntries := 1;
  Store.Put('a', VALUE_A, '', 60);
  Advance(120);

  Store.Put('a', VALUE_B, '', 60);

  Assert.AreEqual(VALUE_B, Store.Get('a'));
  Assert.AreEqual(1, FMemory.Count);
end;

{ Cull through the expiry queue }

procedure TKVMemoryStoreTests.Cull_SkipsAnExpiryTheKeyNoLongerHas;
begin
  Store.Put('a', VALUE_A, '', 60);
  Store.Put('a', VALUE_B);   // written again, now without a TTL
  Advance(120);

  Assert.AreEqual(0, FMemory.Cull, 'the old expiry no longer applies');
  Assert.AreEqual(VALUE_B, Store.Get('a'));
end;

procedure TKVMemoryStoreTests.Cull_StaysCorrectAcrossAQueueRebuild;
var
  LIndex: Integer;
begin
  // Every overwrite leaves a stale item behind; enough of them make the store
  // rebuild its queue, which must keep every entry that still has a TTL.
  Store.Put('cold', VALUE_A, '', 60);
  for LIndex := 1 to 3000 do
  begin
    Advance(0.001);
    Store.Put('hot', VALUE_B, '', 600);
  end;

  Advance(120);
  Assert.AreEqual(1, FMemory.Cull, 'only the cold entry has expired');
  Assert.AreEqual(VALUE_B, Store.Get('hot'));

  Advance(600);
  Assert.AreEqual(1, FMemory.Cull, 'and the hot one, once its last TTL ran out');
  Assert.AreEqual(0, FMemory.Count);
end;

{ Capacity }

procedure TKVMemoryStoreTests.MaxEntries_DefaultsToNoLimit;
var
  LIndex: Integer;
begin
  Assert.AreEqual(0, FMemory.MaxEntries);
  for LIndex := 1 to 100 do
    Store.Put('k' + LIndex.ToString, VALUE_A);
  Assert.AreEqual(100, FMemory.Count);
end;

procedure TKVMemoryStoreTests.MaxEntries_EvictsTheEntryClosestToExpiring;
begin
  FMemory.MaxEntries := 3;
  Store.Put('a', VALUE_A, '', 300);
  Store.Put('b', VALUE_A, '', 60);
  Store.Put('c', VALUE_A, '', 600);

  Store.Put('d', VALUE_A, '', 100);

  Assert.IsFalse(Store.Exists('b'), 'b was the closest to expiring');
  Assert.IsTrue(Store.Exists('a') and Store.Exists('c') and Store.Exists('d'));
  Assert.AreEqual(3, FMemory.Count);
  Assert.AreEqual(1, Integer(FMemory.Evictions));
end;

procedure TKVMemoryStoreTests.MaxEntries_DropsExpiredEntriesBeforeLiveOnes;
begin
  FMemory.SweepBatch := 0;   // so it is MaxEntries that finds the expired one
  FMemory.MaxEntries := 2;
  Store.Put('a', VALUE_A, '', 60);
  Store.Put('b', VALUE_A, '', 600);
  Advance(120);

  Store.Put('c', VALUE_A, '', 600);

  Assert.IsTrue(Store.Exists('b') and Store.Exists('c'));
  Assert.AreEqual(0, Integer(FMemory.Evictions), 'an expired entry is not an eviction');
end;

procedure TKVMemoryStoreTests.MaxEntries_NeverEvictsAnEntryWithoutTTL;
begin
  FMemory.MaxEntries := 2;
  Store.Put('a', VALUE_A);
  Store.Put('b', VALUE_A, '', 3600);

  Store.Put('c', VALUE_A);

  Assert.IsFalse(Store.Exists('b'), 'the only entry with a TTL made room');
  Assert.IsTrue(Store.Exists('a') and Store.Exists('c'));
end;

procedure TKVMemoryStoreTests.MaxEntries_FullOfEntriesWithoutTTL_RaisesAndStoresNothing;
begin
  FMemory.MaxEntries := 2;
  Store.Put('a', VALUE_A);
  Store.Put('b', VALUE_A);

  Assert.WillRaise(
    procedure
    begin
      Store.Put('c', VALUE_A, 'other', 60);
    end, EKVStoreError);

  Assert.AreEqual(2, FMemory.Count);
  Assert.IsTrue(Store.Exists('a') and Store.Exists('b'));
  Assert.IsFalse(MatchStr('other', FMemory.Collections),
    'a refused write starts no collection');
end;

procedure TKVMemoryStoreTests.MaxEntries_OverwritingAKeyNeedsNoRoom;
begin
  FMemory.MaxEntries := 2;
  Store.Put('a', VALUE_A);
  Store.Put('b', VALUE_A);

  Store.Put('a', VALUE_B);

  Assert.AreEqual(VALUE_B, Store.Get('a'));
end;

procedure TKVMemoryStoreTests.MaxEntries_IgnoresAnExpiryTheKeyNoLongerHas;
begin
  FMemory.MaxEntries := 2;
  Store.Put('a', VALUE_A, '', 60);
  Store.Put('a', VALUE_A, '', 900);   // its 60 s expiry is now stale
  Store.Put('b', VALUE_A, '', 300);

  Store.Put('c', VALUE_A, '', 900);

  Assert.IsTrue(Store.Exists('a'), 'a expires at 900 s now, not 60 s');
  Assert.IsFalse(Store.Exists('b'));
end;

procedure TKVMemoryStoreTests.MaxEntries_EvictionIsReportedToWatchers;
var
  LWatch: IKVWatch;
  LChanged: string;
begin
  FMemory.MaxEntries := 1;
  Store.Put('a', VALUE_A, '', 60);

  LChanged := '';
  LWatch := FMemory.Watch('',
    procedure(const AKey: string)
    begin
      LChanged := LChanged + AKey + ';';
    end);

  Store.Put('b', VALUE_A, '', 60);

  Assert.AreEqual('a;b;', LChanged, 'the eviction, then the write');
end;

procedure TKVMemoryStoreTests.MaxEntries_CountsAcrossCollections;
begin
  FMemory.MaxEntries := 2;
  Store.Put('a', VALUE_A, 'one', 60);
  Store.Put('b', VALUE_A, 'two', 300);

  Store.Put('c', VALUE_A, 'three', 300);

  Assert.IsFalse(Store.Exists('a', 'one'));
  Assert.IsTrue(Store.Exists('b', 'two') and Store.Exists('c', 'three'));
end;

procedure TKVMemoryStoreTests.MaxEntries_Negative_Raises;
begin
  Assert.WillRaise(
    procedure
    begin
      FMemory.MaxEntries := -1;
    end, EKVArgumentError);
end;

procedure TKVMemoryStoreTests.MaxEntries_PutManyEvictsAsItGoes;
begin
  FMemory.MaxEntries := 2;

  Store.PutMany(['a', 'b', 'c'], [VALUE_A, VALUE_A, VALUE_A], '', 60);

  Assert.AreEqual(2, FMemory.Count);
  Assert.IsTrue(Store.Exists('c'), 'the last one written is kept');
  Assert.AreEqual(1, Integer(FMemory.Evictions));
end;

initialization
  TDUnitX.RegisterTestFixture(TKVMemoryStoreTests);

end.
