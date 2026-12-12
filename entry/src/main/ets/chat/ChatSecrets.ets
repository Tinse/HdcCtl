import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';

/** Fail closed: unsupported keystores use volatile memory, never plaintext preferences. */
export class ChatSecrets {
  private keys: Map<string, string> = new Map<string, string>();
  private encoder: util.TextEncoder = new util.TextEncoder();

  private alias(id: string): Uint8Array { return this.encoder.encodeInto('hdcctl.chat.' + id); }

  async load(id: string): Promise<string> {
    const cached: string | undefined = this.keys.get(id);
    if (cached !== undefined) { return cached; }
    try {
      const query: asset.AssetMap = new Map();
      query.set(asset.Tag.ALIAS, this.alias(id));
      query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
      const rows: asset.AssetMap[] = await asset.query(query);
      if (rows.length > 0) {
        const secret: asset.Value | undefined = rows[0].get(asset.Tag.SECRET);
        if (secret !== undefined) {
          const key: string = util.TextDecoder.create('utf-8').decodeToString(secret as Uint8Array);
          this.keys.set(id, key);
          return key;
        }
      }
    } catch (_) { /* Missing key or unavailable platform store. */ }
    return '';
  }

  async save(id: string, key: string): Promise<boolean> {
    this.keys.set(id, key);
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, this.alias(id));
    const attrs: asset.AssetMap = new Map();
    attrs.set(asset.Tag.SECRET, this.encoder.encodeInto(key));
    try {
      try { await asset.update(query, attrs); }
      catch (_) {
        attrs.set(asset.Tag.ALIAS, this.alias(id));
        attrs.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
        await asset.add(attrs);
      }
      return true;
    } catch (_) { return false; }
  }

  async remove(id: string): Promise<void> {
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, this.alias(id));
    try { await asset.remove(query); } catch (_) { /* No persisted credential. */ }
    this.keys.delete(id);
  }
}
