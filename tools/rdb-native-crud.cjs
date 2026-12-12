'use strict';
// Platform adapter: affected-row counts come from the write, never a later SELECT changes().
function identifier(value) {
  if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(value)) throw Error('unsafe test SQL identifier');
  return value;
}
class RdbPredicates {
  constructor(table) { this.table = identifier(table); this.clauses = []; this.values = []; }
  equalTo(column, value) { this.clauses.push(identifier(column) + '=?'); this.values.push(value); return this; }
  notEqualTo(column, value) { this.clauses.push(identifier(column) + '<>?'); this.values.push(value); return this; }
  in(column, values) {
    this.clauses.push(identifier(column) + ' IN (' + values.map(() => '?').join(',') + ')');
    this.values.push(...values); return this;
  }
  notIn(column, values) {
    this.clauses.push(identifier(column) + ' NOT IN (' + values.map(() => '?').join(',') + ')');
    this.values.push(...values); return this;
  }
  and() { return this; }
  where() { return this.clauses.length ? ' WHERE ' + this.clauses.join(' AND ') : ''; }
}
function attachNativeCrud(Store) {
  Store.prototype.update = async function(values, predicates) {
    const keys = Object.keys(values);
    const result = await this.executeSql('UPDATE ' + predicates.table + ' SET ' +
      keys.map(key => identifier(key) + '=?').join(',') + predicates.where(),
      keys.map(key => values[key]).concat(predicates.values));
    return Number(result.changes);
  };
  Store.prototype.delete = async function(predicates) {
    const result = await this.executeSql('DELETE FROM ' + predicates.table + predicates.where(), predicates.values);
    return Number(result.changes);
  };
}
module.exports = { RdbPredicates, attachNativeCrud };
