// 01. TinyQuery — call ONLY `transpile()` and watch Parquet, SchemaDiff, Planner & DDL disappear!
//   2.52 MB -> 489 KB (zero-config TS AST) | 163 KB (--gc-relocs)
import type { TinyQueryInstance } from './env.d.ts';

export interface TranspileResult {
  postgres: string;
  sqlite: string;
  mysql: string;
}

export function transpileQueries(tq: TinyQueryInstance, sql: string): TranspileResult {
  return {
    postgres: tq.transpile(sql, 'postgres'),
    sqlite: tq.transpile(sql, 'sqlite'),
    mysql: tq.transpile(sql, 'mysql'),
  };
}

export function runTinyQueryDemo(tq: TinyQueryInstance): TranspileResult[] {
  const unseenQueries = [
    'SELECT id, email FROM accounts WHERE active = true ORDER BY id LIMIT 10',
    'SELECT dept, COUNT(*) AS n FROM employees GROUP BY dept',
  ];
  return unseenQueries.map((sql) => transpileQueries(tq, sql));
}
