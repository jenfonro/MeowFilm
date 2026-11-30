/**
 * One admission lane: a FIFO list of not-yet-dispatched requests plus at most one request inside the driver.
 * `size` counts queued + in-flight (diagnostics only). There is no queue limit and no cancellation: an accepted request always runs to completion.
 */
export function createLane(execute) {
  let head = null, tail = null, size = 0, pump = null;
  async function drain() {
    try {
      while (head) {
        const node = head;
        head = node.next;
        if (!head) tail = null;
        try { node.resolve(await execute(node.input)); }
        catch (error) { node.reject(error); }
        finally { --size; }
      }
    } finally { pump = null; }
  }
  return {
    get size() { return size; },
    idle: () => pump ?? Promise.resolve(),
    admit(input) {
      return new Promise((resolve, reject) => {
        const node = { input, resolve, reject, next: null };
        if (tail) tail.next = node; else head = node;
        tail = node;
        ++size;
        pump ??= drain();
      });
    },
  };
}
