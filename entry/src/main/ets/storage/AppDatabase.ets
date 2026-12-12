import { common } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';

/** Shared application database. Callbacks must use the supplied store directly:
 * nesting withStore/transaction would wait for the current callback to finish. */
export class AppDatabase {
  private static instance: AppDatabase | null = null;
  private opening: Promise<relationalStore.RdbStore>;
  private queue: Promise<void> = Promise.resolve();

  private constructor(context: common.Context) {
    const config: relationalStore.StoreConfig = {
      name: 'hdcctl-v2.db', securityLevel: relationalStore.SecurityLevel.S1
    };
    this.opening = relationalStore.getRdbStore(context, config);
  }

  static get(context: common.Context): AppDatabase {
    if (AppDatabase.instance === null) {
      AppDatabase.instance = new AppDatabase(context);
    }
    return AppDatabase.instance;
  }

  withStore<T>(operation: (store: relationalStore.RdbStore) => Promise<T>): Promise<T> {
    const result: Promise<T> = this.queue.then(async (): Promise<T> => {
      return operation(await this.opening);
    });
    this.queue = result.then((): void => {}, (): void => {});
    return result;
  }

  transaction<T>(operation: (store: relationalStore.RdbStore) => Promise<T>): Promise<T> {
    return this.withStore(async (store: relationalStore.RdbStore): Promise<T> => {
      store.beginTransaction();
      try {
        const value: T = await operation(store);
        store.commit();
        return value;
      } catch (error) {
        store.rollBack();
        throw error as Error;
      }
    });
  }
}
