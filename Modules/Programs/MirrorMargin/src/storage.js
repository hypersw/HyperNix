const databaseName = "mirror-margin";
const sessionStore = "session";
const bookStore = "books";
const countStore = "lookup-counts";
const bodyStore = "lookup-bodies";
const eventStore = "lookup-events";
let databasePromise;

function requestResult(request) {
  return new Promise((resolve, reject) => {
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error);
  });
}

function committed(transaction) {
  return new Promise((resolve, reject) => {
    transaction.oncomplete = resolve;
    transaction.onabort = () => reject(transaction.error ?? new Error("Local storage transaction aborted."));
  });
}

function bookBlob(book) {
  if (book.blob instanceof Blob) return book.blob;
  if (book.bytes instanceof ArrayBuffer || ArrayBuffer.isView(book.bytes)) return new Blob([book.bytes]);
  if (Array.isArray(book.bytes)) return new Blob([Uint8Array.from(book.bytes)]);
  if (typeof book.source === "string") return new Blob([book.source]);
  throw new Error("The stored book has no readable body.");
}

function upgrade(request) {
  const database = request.result;
  const transaction = request.transaction;
  const session = database.objectStoreNames.contains(sessionStore)
    ? transaction.objectStore(sessionStore)
    : database.createObjectStore(sessionStore);
  const books = database.createObjectStore(bookStore);
  const counts = database.createObjectStore(countStore, { keyPath: "key" });
  const bodies = database.createObjectStore(bodyStore, { keyPath: "key" });
  if (!database.objectStoreNames.contains(eventStore)) database.createObjectStore(eventStore, { keyPath: "id" });

  const previousSession = session.get("current");
  previousSession.onsuccess = () => {
    if (!previousSession.result) return;
    const { books: previousBooks, ...state } = previousSession.result;
    for (const [pane, book] of Object.entries(previousBooks ?? {})) {
      books.put({ name: book.name, blob: bookBlob(book) }, pane);
    }
    session.put(state, "current");
  };

  const legacyLookupStore = "lookups";
  if (!database.objectStoreNames.contains(legacyLookupStore)) return;
  const previousLookups = transaction.objectStore(legacyLookupStore).openCursor();
  previousLookups.onsuccess = () => {
    const cursor = previousLookups.result;
    if (!cursor) {
      // Removing the old store is part of the same transaction as the copies.
      // Any failure rolls the entire upgrade back, including this removal.
      database.deleteObjectStore(legacyLookupStore);
      return;
    }
    const { key, count, ...body } = cursor.value;
    counts.put({ key, count, lastViewedAt: body.lastViewedAt });
    bodies.put({ key, ...body });
    cursor.continue();
  };
}

function openDatabase() {
  databasePromise ??= new Promise((resolve, reject) => {
    const request = indexedDB.open(databaseName, 3);
    request.onupgradeneeded = () => upgrade(request);
    request.onblocked = () => {
      // A v2 tab can leave a connection open. Once it closes, this request
      // resumes automatically, without dropping its pending storage work.
      console.warn("Close older MirrorMargin tabs to finish upgrading local storage.");
      window.dispatchEvent(new Event("mirror-margin-storage-blocked"));
    };
    request.onsuccess = () => {
      const database = request.result;
      database.onversionchange = () => {
        database.close();
        databasePromise = undefined;
      };
      resolve(database);
    };
    request.onerror = () => {
      databasePromise = undefined;
      reject(request.error);
    };
  });
  return databasePromise;
}

export async function loadReadingSession() {
  const database = await openDatabase();
  const transaction = database.transaction([sessionStore, bookStore]);
  const books = transaction.objectStore(bookStore);
  const [state, left, right] = await Promise.all([
    requestResult(transaction.objectStore(sessionStore).get("current")),
    requestResult(books.get("left")),
    requestResult(books.get("right")),
  ]);
  if (!state && !left && !right) return null;
  return { ...state, books: { left, right } };
}

export async function saveReadingSession(state, bookUpdate) {
  const database = await openDatabase();
  const transaction = database.transaction(bookUpdate ? [sessionStore, bookStore] : [sessionStore], "readwrite");
  if (bookUpdate) transaction.objectStore(bookStore).put(bookUpdate.book, bookUpdate.pane);
  transaction.objectStore(sessionStore).put(state, "current");
  await committed(transaction);
}

export async function loadLookupCounts() {
  const database = await openDatabase();
  return requestResult(database.transaction(countStore).objectStore(countStore).getAll());
}

export async function loadLookupBody(key) {
  const database = await openDatabase();
  return requestResult(database.transaction(bodyStore).objectStore(bodyStore).get(key));
}

export async function saveLookup(record, { replaceBody }) {
  const database = await openDatabase();
  const transaction = database.transaction(replaceBody ? [countStore, bodyStore, eventStore] : [countStore, eventStore], "readwrite");
  const counts = transaction.objectStore(countStore);
  const previous = counts.get(record.key);
  let count;
  previous.onsuccess = () => {
    count = (previous.result?.count ?? 0) + 1;
    const { count: displayedCount, ...body } = record;
    counts.put({ key: body.key, count, lastViewedAt: body.lastViewedAt });
    if (replaceBody) transaction.objectStore(bodyStore).put(body);
    transaction.objectStore(eventStore).put({
      id: crypto.randomUUID(), key: body.key, occurredAt: body.lastViewedAt, answer: body.answer,
    });
  };
  await committed(transaction);
  return count;
}
