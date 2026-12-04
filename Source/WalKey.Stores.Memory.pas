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
///   The in-process store: a dictionary of collections, each a dictionary of
///   entries, behind one lock. It is the reference implementation the
///   conformance suite is written against, the store wrappers are tested over,
///   and the one to reach for in tests and development.
///
///   Entries are held as TKVEntry records, so nothing is serialized on the way
///   in or out - but a value is still a string, never a live object, which
///   keeps the memory store honest about the contract the persistent ones have
///   to meet.
/// </summary>
unit WalKey.Stores.Memory;

interface

uses
  System.SysUtils, System.SyncObjs, System.Generics.Collections,
  WalKey.Core;

const
  /// <summary>
  ///   How many expired entries a write sweeps away at most, by default. See
  ///   TKVMemoryStore.SweepBatch.
  /// </summary>
  KV_MEMORY_SWEEP_BATCH = 16;

type
  TKVMemoryWatch = class;

  /// <summary>
  ///   Keeps everything in memory, for as long as the instance lives. Keys and
  ///   collection names are case-sensitive, and instances are thread-safe.
  ///
  ///   A watch is told synchronously, on the writer's thread and under the
  ///   store's lock, so by the time a Put returns every watcher already
  ///   knows.
  ///
  ///   Every entry with a TTL is also kept in an expiry queue, soonest first.
  ///   It is what lets a write sweep away a few expired entries on its way in
  ///   (SweepBatch), Cull cost what it removes rather than what the store
  ///   holds, and MaxEntries choose what to drop when the store is full: the
  ///   entry closest to expiring, never one without a TTL - the policy Redis
  ///   calls volatile-ttl.
  /// </summary>
  TKVMemoryStore = class(TKVStoreBase,
    IKeyValueEnumerable,
    IKeyValueCullable,
    IKeyValueDestroyable,
    IKeyValueWatchable)
  private type
    TEntries = TDictionary<string, TKVEntry>;

    /// <summary>
    ///   One entry's place in the expiry order: when it expires, and where it
    ///   is stored.
    /// </summary>
    TExpiry = record
      ExpiresAt: TDateTime;
      Collection: string;
      Key: string;
    end;

    /// <summary>
    ///   Every entry with a TTL, soonest to expire first: a binary min-heap.
    ///   An item is never updated in place. Overwriting or deleting an entry
    ///   leaves its item behind, stale, and a popped item only counts while
    ///   the entry under its key still expires at that very instant.
    /// </summary>
    TExpiryQueue = class
    private
      FItems: TList<TExpiry>;
      procedure Swap(AIndex, BIndex: Integer);
      procedure SiftUp(AIndex: Integer);
      procedure SiftDown(AIndex: Integer);
    public
      constructor Create;
      destructor Destroy; override;
      procedure Push(const AItem: TExpiry);
      function TryPeek(out AItem: TExpiry): Boolean;
      procedure Pop;
      procedure Clear;
      function Count: Integer;
    end;
  private
    FLock: TCriticalSection;
    FCollections: TObjectDictionary<string, TEntries>;
    { Not owned: a watch removes itself when it is released. }
    FWatches: TList<TKVMemoryWatch>;
    FExpiries: TExpiryQueue;
    { The queue is rebuilt from the entries once it holds more items than
      this, so stale items left by overwrites cannot pile up for ever. }
    FRebuildAt: Integer;
    FMaxEntries: Integer;
    FSweepBatch: Integer;
    FEvictions: Int64;

    function GetMaxEntries: Integer;
    procedure SetMaxEntries(const AValue: Integer);
    function GetSweepBatch: Integer;
    procedure SetSweepBatch(const AValue: Integer);
    function GetEvictions: Int64;

    /// <summary>
    ///   Entries held across every collection, expired ones included. The
    ///   caller must hold the lock.
    /// </summary>
    function EntryCount: Integer;

    /// <summary>
    ///   Records an entry's expiry, rebuilding the queue when stale items
    ///   have made it too large. The caller must hold the lock.
    /// </summary>
    procedure TrackExpiry(const ACollection, AKey: string; const AExpiresAt: TDateTime);

    /// <summary>
    ///   Rebuilds the expiry queue from the entries, dropping every stale
    ///   item. The caller must hold the lock.
    /// </summary>
    procedure RebuildExpiries;

    /// <summary>
    ///   Removes the entry an expiry item stands for, if it is still the one
    ///   stored under the key. The caller must hold the lock.
    /// </summary>
    /// <param name="AItem">The item just popped from the queue</param>
    /// <param name="AEntry">Receives the entry removed</param>
    /// <returns>False when the item was stale and nothing was removed</returns>
    function RemoveTracked(const AItem: TExpiry; out AEntry: TKVEntry): Boolean;

    /// <summary>
    ///   Removes expired entries, soonest first, looking at no more than
    ///   ALimit queue items. The caller must hold the lock.
    /// </summary>
    /// <returns>How many entries were removed</returns>
    function Sweep(const ANow: TDateTime; const ALimit: Integer): Integer;

    /// <summary>
    ///   Removes entries, soonest to expire first, until there is room for one
    ///   more under MaxEntries. Raises EKVStoreError when only entries without
    ///   a TTL are left. The caller must hold the lock.
    /// </summary>
    /// <param name="ANow">The instant of the write that needs the room</param>
    /// <param name="AKey">The key being written, for the error message</param>
    procedure MakeRoom(const ANow: TDateTime; const AKey: string);

    /// <summary>
    ///   Tells every watch on ACollection - every watch at all, when
    ///   ACollection is '' - that AKey changed. The caller must hold the lock.
    /// </summary>
    procedure Notify(const ACollection, AKey: string);

    /// <summary>
    ///   Forgets a watch that is being released.
    /// </summary>
    procedure RemoveWatch(const AWatch: TKVMemoryWatch);

    /// <summary>
    ///   The entries of a collection. The caller must hold the lock.
    /// </summary>
    /// <param name="ACollection">The resolved collection name</param>
    /// <param name="ACreate">Whether to start the collection when it is new</param>
    /// <returns>The collection's entries, or nil when it does not exist</returns>
    function EntriesOf(const ACollection: string; const ACreate: Boolean): TEntries;
  protected

    /// <summary>
    ///   Fetches the entry stored under a key, expired or not.
    /// </summary>
    /// <param name="ACollection">The resolved collection name</param>
    /// <param name="AKey">The validated key</param>
    /// <param name="AEntry">Receives the entry as stored</param>
    /// <returns>True when something was stored under the key</returns>
    function DoTryGet(const ACollection, AKey: string; out AEntry: TKVEntry): Boolean; override;

    /// <summary>
    ///   Stores an entry, starting the collection if this is its first key.
    /// </summary>
    /// <param name="ACollection">The resolved collection name</param>
    /// <param name="AKey">The validated key</param>
    /// <param name="AEntry">The entry to store, expiry already computed</param>
    procedure DoPut(const ACollection, AKey: string; const AEntry: TKVEntry); override;
    /// <summary>
    ///   Removes whatever is stored under a key, expired or not.
    /// </summary>
    /// <param name="ACollection">The resolved collection name</param>
    /// <param name="AKey">The validated key</param>
    /// <returns>True when something was removed</returns>
    function DoDelete(const ACollection, AKey: string): Boolean; override;

    /// <summary>
    ///   Removes a key and reports whether what was there was live. The lookup
    ///   and the removal happen under one lock, so the answer and the removal
    ///   cannot disagree with each other.
    /// </summary>
    /// <param name="ACollection">The resolved collection name</param>
    /// <param name="AKey">The validated key</param>
    /// <param name="ANow">The UTC instant to judge the entry's expiry against</param>
    /// <returns>True when a live entry was removed</returns>
    function DoDeleteLive(const ACollection, AKey: string; const ANow: TDateTime): Boolean; override;

    /// <summary>
    ///   Drops an entry a read found expired, re-checking the expiry under the
    ///   lock so a value written by another thread in between survives.
    /// </summary>
    /// <param name="ACollection">The resolved collection name</param>
    /// <param name="AKey">The validated key</param>
    /// <param name="ANow">The UTC instant the entry was judged expired at</param>
    procedure DoDropExpired(const ACollection, AKey: string; const ANow: TDateTime); override;
  public
    /// <summary>
    ///   Builds an empty store.
    /// </summary>
    /// <param name="AClock">
    ///   Where the store reads "now" from. Leave it nil for the wall clock.
    /// </param>
    constructor Create(const AClock: TKVClock = nil); override;
    destructor Destroy; override;

    /// <summary>
    ///   The live keys of a collection. Expired entries are not reported, even
    ///   when they are still stored.
    /// </summary>
    /// <param name="ACollection">Collection to list; '' is the default one</param>
    function Keys(const ACollection: string = ''): TArray<string>;

    /// <summary>
    ///   Every collection the store knows about, empty ones included.
    /// </summary>
    function Collections: TArray<string>;

    /// <summary>
    ///   Drops every expired entry, across every collection.
    /// </summary>
    /// <returns>How many entries were removed</returns>
    function Cull: Integer;

    /// <summary>
    ///   Drops a whole collection and everything in it.
    /// </summary>
    /// <param name="AName">The collection to drop; '' is the default one</param>
    /// <returns>True when the collection existed</returns>
    function DestroyCollection(const AName: string): Boolean;

    /// <summary>
    ///   Empties the store.
    /// </summary>
    procedure DestroyAll;

    /// <summary>
    ///   Reports every write and removal in a collection, synchronously.
    /// </summary>
    /// <param name="ACollection">The collection to watch; '' is the default one</param>
    /// <param name="AOnChange">Called once per change; nil is refused</param>
    function Watch(const ACollection: string; const AOnChange: TKVChangeProc): IKVWatch;

    /// <summary>
    ///   Entries held, expired ones included until they are read, culled or
    ///   swept by a write.
    /// </summary>
    function Count: Integer;

    /// <summary>
    ///   How many entries the store holds at most; 0, the default, is no
    ///   limit. A write of a new key into a full store first makes room by
    ///   removing entries that have a TTL, the soonest to expire first - so
    ///   expired entries go before live ones. An entry without a TTL is never
    ///   removed: when nothing else is left, the write raises EKVStoreError
    ///   and nothing is stored. Overwriting a key never needs room.
    /// </summary>
    /// <remarks>
    ///   Lowering the limit below what the store holds removes nothing at
    ///   once; the next write of a new key brings the store back under it.
    /// </remarks>
    property MaxEntries: Integer read GetMaxEntries write SetMaxEntries;

    /// <summary>
    ///   How many expired entries a write may sweep away, at most, on its way
    ///   in: KV_MEMORY_SWEEP_BATCH by default, 0 to leave expiry wholly lazy.
    ///   Each write looks only at the entries that expired soonest, so the
    ///   cost of a write stays bounded whatever the store's size.
    /// </summary>
    property SweepBatch: Integer read GetSweepBatch write SetSweepBatch;

    /// <summary>
    ///   How many live entries MaxEntries has removed since the store was
    ///   built. Expired entries it removed are not counted: they were gone
    ///   already for every reader.
    /// </summary>
    property Evictions: Int64 read GetEvictions;
  end;

  /// <summary>
  ///   What TKVMemoryStore.Watch returns. It holds the store, so the store
  ///   outlives every watch on it, and it is always live.
  /// </summary>
  TKVMemoryWatch = class(TInterfacedObject, IKVWatch)
  private
    FStore: TKVMemoryStore;
    FStoreRef: IKeyValue;
    FCollection: string;
    FOnChange: TKVChangeProc;
  public
    constructor Create(const AStore: TKVMemoryStore; const ACollection: string;
      const AOnChange: TKVChangeProc);
    destructor Destroy; override;
    function IsLive: Boolean;
  end;

implementation

uses
  System.Math;

const
  { The expiry queue is never rebuilt below this many items. }
  EXPIRY_REBUILD_FLOOR = 1024;

resourcestring
  SKVNoChangeHandler = 'A watch needs a handler to report changes to';
  SKVMemoryStoreFull = 'The store is full: it holds %d entries and none of them has a TTL, so none can make room for "%s"';
  SKVNegativeMaxEntries = 'MaxEntries cannot be negative (0 is no limit)';
  SKVNegativeSweepBatch = 'SweepBatch cannot be negative (0 turns sweeping off)';

{ TKVMemoryStore.TExpiryQueue }

constructor TKVMemoryStore.TExpiryQueue.Create;
begin
  inherited Create;
  FItems := TList<TExpiry>.Create;
end;

destructor TKVMemoryStore.TExpiryQueue.Destroy;
begin
  FItems.Free;
  inherited;
end;

procedure TKVMemoryStore.TExpiryQueue.Swap(AIndex, BIndex: Integer);
var
  LItem: TExpiry;
begin
  LItem := FItems[AIndex];
  FItems[AIndex] := FItems[BIndex];
  FItems[BIndex] := LItem;
end;

procedure TKVMemoryStore.TExpiryQueue.SiftUp(AIndex: Integer);
var
  LParent: Integer;
begin
  while AIndex > 0 do
  begin
    LParent := (AIndex - 1) div 2;
    if FItems[LParent].ExpiresAt <= FItems[AIndex].ExpiresAt then
      Break;
    Swap(AIndex, LParent);
    AIndex := LParent;
  end;
end;

procedure TKVMemoryStore.TExpiryQueue.SiftDown(AIndex: Integer);
var
  LChild, LSmallest: Integer;
begin
  while True do
  begin
    LSmallest := AIndex;
    LChild := 2 * AIndex + 1;
    if (LChild < FItems.Count) and (FItems[LChild].ExpiresAt < FItems[LSmallest].ExpiresAt) then
      LSmallest := LChild;
    Inc(LChild);
    if (LChild < FItems.Count) and (FItems[LChild].ExpiresAt < FItems[LSmallest].ExpiresAt) then
      LSmallest := LChild;
    if LSmallest = AIndex then
      Break;
    Swap(AIndex, LSmallest);
    AIndex := LSmallest;
  end;
end;

procedure TKVMemoryStore.TExpiryQueue.Push(const AItem: TExpiry);
begin
  FItems.Add(AItem);
  SiftUp(FItems.Count - 1);
end;

function TKVMemoryStore.TExpiryQueue.TryPeek(out AItem: TExpiry): Boolean;
begin
  Result := FItems.Count > 0;
  if Result then
    AItem := FItems[0]
  else
    AItem := Default(TExpiry);
end;

procedure TKVMemoryStore.TExpiryQueue.Pop;
var
  LLast: Integer;
begin
  LLast := FItems.Count - 1;
  if LLast < 0 then
    Exit;

  FItems[0] := FItems[LLast];
  FItems.Delete(LLast);
  if FItems.Count > 0 then
    SiftDown(0);
end;

procedure TKVMemoryStore.TExpiryQueue.Clear;
begin
  FItems.Clear;
end;

function TKVMemoryStore.TExpiryQueue.Count: Integer;
begin
  Result := FItems.Count;
end;

{ TKVMemoryStore }

constructor TKVMemoryStore.Create(const AClock: TKVClock);
begin
  inherited Create(AClock);
  FLock := TCriticalSection.Create;
  FCollections := TObjectDictionary<string, TEntries>.Create([doOwnsValues]);
  FWatches := TList<TKVMemoryWatch>.Create;
  FExpiries := TExpiryQueue.Create;
  FRebuildAt := EXPIRY_REBUILD_FLOOR;
  FSweepBatch := KV_MEMORY_SWEEP_BATCH;
end;

destructor TKVMemoryStore.Destroy;
begin
  // Every watch holds the store, so by now there are none left.
  FWatches.Free;
  FExpiries.Free;
  FCollections.Free;
  FLock.Free;
  inherited;
end;

function TKVMemoryStore.GetMaxEntries: Integer;
begin
  FLock.Enter;
  try
    Result := FMaxEntries;
  finally
    FLock.Leave;
  end;
end;

procedure TKVMemoryStore.SetMaxEntries(const AValue: Integer);
begin
  if AValue < 0 then
    raise EKVArgumentError.Create(SKVNegativeMaxEntries);

  FLock.Enter;
  try
    FMaxEntries := AValue;
  finally
    FLock.Leave;
  end;
end;

function TKVMemoryStore.GetSweepBatch: Integer;
begin
  FLock.Enter;
  try
    Result := FSweepBatch;
  finally
    FLock.Leave;
  end;
end;

procedure TKVMemoryStore.SetSweepBatch(const AValue: Integer);
begin
  if AValue < 0 then
    raise EKVArgumentError.Create(SKVNegativeSweepBatch);

  FLock.Enter;
  try
    FSweepBatch := AValue;
  finally
    FLock.Leave;
  end;
end;

function TKVMemoryStore.GetEvictions: Int64;
begin
  FLock.Enter;
  try
    Result := FEvictions;
  finally
    FLock.Leave;
  end;
end;

function TKVMemoryStore.EntryCount: Integer;
var
  LEntries: TEntries;
begin
  Result := 0;
  for LEntries in FCollections.Values do
    Inc(Result, LEntries.Count);
end;

procedure TKVMemoryStore.TrackExpiry(const ACollection, AKey: string; const AExpiresAt: TDateTime);
var
  LItem: TExpiry;
begin
  LItem.ExpiresAt := AExpiresAt;
  LItem.Collection := ACollection;
  LItem.Key := AKey;
  FExpiries.Push(LItem);

  // Overwrites leave stale items behind until their instant comes. A key
  // rewritten often with a long TTL would grow the queue far past the
  // entries it stands for, so once it is twice as large as when it was last
  // rebuilt, it is rebuilt from what is actually stored.
  if FExpiries.Count > FRebuildAt then
    RebuildExpiries;
end;

procedure TKVMemoryStore.RebuildExpiries;
var
  LCollection: TPair<string, TEntries>;
  LEntry: TPair<string, TKVEntry>;
  LItem: TExpiry;
begin
  FExpiries.Clear;
  for LCollection in FCollections do
    for LEntry in LCollection.Value do
      if LEntry.Value.HasExpiry then
      begin
        LItem.ExpiresAt := LEntry.Value.ExpiresAt;
        LItem.Collection := LCollection.Key;
        LItem.Key := LEntry.Key;
        FExpiries.Push(LItem);
      end;

  FRebuildAt := Max(EXPIRY_REBUILD_FLOOR, 2 * FExpiries.Count);
end;

function TKVMemoryStore.RemoveTracked(const AItem: TExpiry; out AEntry: TKVEntry): Boolean;
var
  LEntries: TEntries;
begin
  // The item is current only while the entry under its key still expires at
  // the instant it recorded. Anything else - no entry, an entry without a
  // TTL, one written again since - makes it a leftover of an earlier write.
  LEntries := EntriesOf(AItem.Collection, False);
  Result := Assigned(LEntries) and LEntries.TryGetValue(AItem.Key, AEntry)
    and AEntry.HasExpiry and (AEntry.ExpiresAt = AItem.ExpiresAt);
  if Result then
    LEntries.Remove(AItem.Key);
end;

function TKVMemoryStore.Sweep(const ANow: TDateTime; const ALimit: Integer): Integer;
var
  LItem: TExpiry;
  LEntry: TKVEntry;
  LLooked: Integer;
begin
  // Stale items count towards the limit as well: what bounds the cost of a
  // write is how much of the queue it looks at, not how much it removes.
  Result := 0;
  LLooked := 0;
  while (LLooked < ALimit) and FExpiries.TryPeek(LItem) and (LItem.ExpiresAt <= ANow) do
  begin
    FExpiries.Pop;
    Inc(LLooked);
    // Expiry is not a change, so nobody is told
    if RemoveTracked(LItem, LEntry) then
      Inc(Result);
  end;
end;

procedure TKVMemoryStore.MakeRoom(const ANow: TDateTime; const AKey: string);
var
  LCount: Integer;
  LItem: TExpiry;
  LEntry: TKVEntry;
begin
  LCount := EntryCount;
  while LCount >= FMaxEntries do
  begin
    // The queue holds exactly the entries with a TTL, soonest first, so the
    // expired ones go before any live one. Once it is empty, what is left
    // has no TTL and is not the store's to throw away.
    if not FExpiries.TryPeek(LItem) then
      raise EKVStoreError.CreateFmt(SKVMemoryStoreFull, [LCount, AKey]);

    FExpiries.Pop;
    if not RemoveTracked(LItem, LEntry) then
      Continue;

    Dec(LCount);
    if not LEntry.IsExpiredAt(ANow) then
    begin
      // A live entry going before its time is a change a watcher must hear
      // of: a near cache over this store would otherwise keep serving it.
      Inc(FEvictions);
      Notify(LItem.Collection, LItem.Key);
    end;
  end;
end;

function TKVMemoryStore.EntriesOf(const ACollection: string; const ACreate: Boolean): TEntries;
begin
  if FCollections.TryGetValue(ACollection, Result) then
    Exit;

  if not ACreate then
    Exit(nil);

  Result := TEntries.Create;
  FCollections.Add(ACollection, Result);
end;

function TKVMemoryStore.DoTryGet(const ACollection, AKey: string; out AEntry: TKVEntry): Boolean;
var
  LEntries: TEntries;
begin
  AEntry := Default(TKVEntry);
  FLock.Enter;
  try
    LEntries := EntriesOf(ACollection, False);
    Result := Assigned(LEntries) and LEntries.TryGetValue(AKey, AEntry);
  finally
    FLock.Leave;
  end;
end;

procedure TKVMemoryStore.DoPut(const ACollection, AKey: string; const AEntry: TKVEntry);
var
  LEntries: TEntries;
begin
  // The entry's own CreatedAt is "now": reading the clock again here would
  // break PutMany's promise of one clock read per batch.
  FLock.Enter;
  try
    if FSweepBatch > 0 then
      Sweep(AEntry.CreatedAt, FSweepBatch);

    // Room is made before the collection is started, so a write refused for
    // want of room leaves no empty collection behind. The sweep above may
    // just have removed the key, which then needs room like any new one.
    if FMaxEntries > 0 then
    begin
      LEntries := EntriesOf(ACollection, False);
      if not (Assigned(LEntries) and LEntries.ContainsKey(AKey)) then
        MakeRoom(AEntry.CreatedAt, AKey);
    end;

    EntriesOf(ACollection, True).AddOrSetValue(AKey, AEntry);
    if AEntry.HasExpiry then
      TrackExpiry(ACollection, AKey, AEntry.ExpiresAt);
    Notify(ACollection, AKey);
  finally
    FLock.Leave;
  end;
end;

function TKVMemoryStore.DoDelete(const ACollection, AKey: string): Boolean;
var
  LEntries: TEntries;
begin
  FLock.Enter;
  try
    LEntries := EntriesOf(ACollection, False);
    Result := Assigned(LEntries) and LEntries.ContainsKey(AKey);
    if Result then
    begin
      LEntries.Remove(AKey);
      Notify(ACollection, AKey);
    end;
  finally
    FLock.Leave;
  end;
end;

function TKVMemoryStore.DoDeleteLive(const ACollection, AKey: string; const ANow: TDateTime): Boolean;
var
  LEntries: TEntries;
  LEntry: TKVEntry;
begin
  FLock.Enter;
  try
    LEntries := EntriesOf(ACollection, False);
    Result := Assigned(LEntries) and LEntries.TryGetValue(AKey, LEntry)
      and not LEntry.IsExpiredAt(ANow);
    if Assigned(LEntries) and LEntries.ContainsKey(AKey) then
    begin
      LEntries.Remove(AKey);
      Notify(ACollection, AKey);
    end;
  finally
    FLock.Leave;
  end;
end;

procedure TKVMemoryStore.DoDropExpired(const ACollection, AKey: string; const ANow: TDateTime);
var
  LEntries: TEntries;
  LEntry: TKVEntry;
begin
  // Re-check under the lock: between the read that found the entry expired and
  // this call, another thread may have written a fresh value under the key.
  FLock.Enter;
  try
    LEntries := EntriesOf(ACollection, False);
    if Assigned(LEntries) and LEntries.TryGetValue(AKey, LEntry)
       and LEntry.IsExpiredAt(ANow) then
      LEntries.Remove(AKey);
  finally
    FLock.Leave;
  end;
end;

function TKVMemoryStore.Keys(const ACollection: string): TArray<string>;
var
  LEntries: TEntries;
  LPair: TPair<string, TKVEntry>;
  LNow: TDateTime;
  LCount: Integer;
begin
  Result := nil;
  LNow := UtcNow;

  FLock.Enter;
  try
    LEntries := EntriesOf(ResolveCollection(ACollection), False);
    if not Assigned(LEntries) then
      Exit;

    SetLength(Result, LEntries.Count);
    LCount := 0;
    for LPair in LEntries do
      if not LPair.Value.IsExpiredAt(LNow) then
      begin
        Result[LCount] := LPair.Key;
        Inc(LCount);
      end;
    SetLength(Result, LCount);
  finally
    FLock.Leave;
  end;
end;

function TKVMemoryStore.Collections: TArray<string>;
begin
  FLock.Enter;
  try
    Result := FCollections.Keys.ToArray;
  finally
    FLock.Leave;
  end;
end;

function TKVMemoryStore.Cull: Integer;
var
  LNow: TDateTime;
begin
  LNow := UtcNow;

  // The expiry queue holds every entry with a TTL, soonest first, so the
  // sweep stops at the first live one: it costs what it removes, not what
  // the store holds.
  FLock.Enter;
  try
    Result := Sweep(LNow, MaxInt);
  finally
    FLock.Leave;
  end;
end;

function TKVMemoryStore.DestroyCollection(const AName: string): Boolean;
var
  LCollection: string;
begin
  // Resolved once, before the lock: resolving twice could name two different
  // collections if the default changed in between.
  LCollection := ResolveCollection(AName);

  FLock.Enter;
  try
    Result := FCollections.ContainsKey(LCollection);
    if Result then
    begin
      FCollections.Remove(LCollection);
      Notify(LCollection, '');
    end;
  finally
    FLock.Leave;
  end;
end;

procedure TKVMemoryStore.DestroyAll;
begin
  FLock.Enter;
  try
    FCollections.Clear;
    FExpiries.Clear;
    FRebuildAt := EXPIRY_REBUILD_FLOOR;
    Notify('', '');
  finally
    FLock.Leave;
  end;
end;

procedure TKVMemoryStore.Notify(const ACollection, AKey: string);
var
  LWatch: TKVMemoryWatch;
begin
  for LWatch in FWatches do
    if (ACollection = '') or (LWatch.FCollection = ACollection) then
      try
        LWatch.FOnChange(AKey);
      except
        // A handler must not raise. If one does anyway, the write it is being
        // told about has already happened, and failing the write would report
        // it as not having happened.
      end;
end;

function TKVMemoryStore.Watch(const ACollection: string; const AOnChange: TKVChangeProc): IKVWatch;
var
  LWatch: TKVMemoryWatch;
begin
  if not Assigned(AOnChange) then
    raise EKVArgumentError.Create(SKVNoChangeHandler);

  LWatch := TKVMemoryWatch.Create(Self, ResolveCollection(ACollection), AOnChange);
  Result := LWatch;

  FLock.Enter;
  try
    FWatches.Add(LWatch);
  finally
    FLock.Leave;
  end;
end;

procedure TKVMemoryStore.RemoveWatch(const AWatch: TKVMemoryWatch);
begin
  // Under the lock, so a notification in progress finishes before the watch
  // it is calling goes away.
  FLock.Enter;
  try
    FWatches.Remove(AWatch);
  finally
    FLock.Leave;
  end;
end;

function TKVMemoryStore.Count: Integer;
var
  LEntries: TEntries;
begin
  Result := 0;
  FLock.Enter;
  try
    for LEntries in FCollections.Values do
      Inc(Result, LEntries.Count);
  finally
    FLock.Leave;
  end;
end;

{ TKVMemoryWatch }

constructor TKVMemoryWatch.Create(const AStore: TKVMemoryStore;
  const ACollection: string; const AOnChange: TKVChangeProc);
begin
  inherited Create;
  FStore := AStore;
  FStoreRef := AStore;
  FCollection := ACollection;
  FOnChange := AOnChange;
end;

destructor TKVMemoryWatch.Destroy;
begin
  FStore.RemoveWatch(Self);
  FStoreRef := nil;
  inherited;
end;

function TKVMemoryWatch.IsLive: Boolean;
begin
  // Nothing between the store and its watchers can drop a notification.
  Result := True;
end;

end.
