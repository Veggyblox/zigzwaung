#!/usr/bin/env python3
import sqlite3
import sys
import os
import collections

def get_tables(conn):
    cur = conn.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name;")
    return [r[0] for r in cur.fetchall()]

def table_info(conn, table):
    cur = conn.execute(f"PRAGMA table_info(\"{table}\");")
    return [dict(zip([c[0] for c in cur.description], r)) for r in cur.fetchall()]

def foreign_keys(conn, table):
    cur = conn.execute(f"PRAGMA foreign_key_list(\"{table}\");")
    return [dict(zip([c[0] for c in cur.description], r)) for r in cur.fetchall()]

def pick_table(tables, keywords):
    for k in keywords:
        for t in tables:
            if k in t.lower():
                return t
    return None

def pick_name_column(cols):
    names = [c['name'] for c in cols]
    # preference: exact 'name', then endswith '_name', then contains 'name'
    for n in names:
        if n.lower() == 'name':
            return n
    for n in names:
        if n.lower().endswith('_name'):
            return n
    for n in names:
        if 'name' in n.lower():
            return n
    return None

def pick_pk_column(cols, table):
    for c in cols:
        if c.get('pk'):
            return c['name']
    # fallback: first column named id or table_id
    for c in cols:
        if c['name'].lower() == 'id':
            return c['name']
    for c in cols:
        if c['name'].lower().endswith('_id'):
            return c['name']
    # last resort: rowid
    return None

def find_fk_by_target(conn, src_table, target_table):
    fks = foreign_keys(conn, src_table)
    for fk in fks:
        if fk.get('table') and fk['table'].lower() == target_table.lower():
            return fk  # has from (src col) -> to (target col)
    return None

def find_column_like(cols, pattern):
    for c in cols:
        if pattern in c['name'].lower():
            return c['name']
    return None

def build_query(conn, cust_table, prod_table, country_table):
    cols_c = table_info(conn, cust_table)
    cols_p = table_info(conn, prod_table) if prod_table else []
    cols_co = table_info(conn, country_table) if country_table else []

    cust_name_col = pick_name_column(cols_c) or pick_column_that_might_be_name(cols_c)
    prod_name_col = pick_name_column(cols_p) if cols_p else None
    country_name_col = pick_name_column(cols_co) if cols_co else None

    pk_c = pick_pk_column(cols_c, cust_table) or 'rowid'
    pk_p = pick_pk_column(cols_p, prod_table) if prod_table else None
    pk_co = pick_pk_column(cols_co, country_table) if country_table else None

    joins = []
    select_cols = []
    select_cols.append(f"c.\"{cust_name_col or pk_c}\" AS customer_name")
    if prod_table and prod_name_col:
        select_cols.append(f"p.\"{prod_name_col}\" AS product_name")
    if country_table and country_name_col:
        select_cols.append(f"co.\"{country_name_col}\" AS country_name")

    # attempt to use declared foreign keys first
    used_tables = set(['c'])
    sql = f"FROM \"{cust_table}\" c"
    # Join products
    if prod_table:
        fk = find_fk_by_target(conn, prod_table, cust_table)
        if fk:
            # product -> customer
            sql += f" JOIN \"{prod_table}\" p ON p.\"{fk['from']}\" = c.\"{fk['to']}\""
            used_tables.add('p')
        else:
            fk2 = find_fk_by_target(conn, cust_table, prod_table)
            if fk2:
                sql += f" JOIN \"{prod_table}\" p ON c.\"{fk2['from']}\" = p.\"{fk2['to']}\""
                used_tables.add('p')
            else:
                # heuristic: product has column like customer_id
                prod_cols = [c['name'] for c in cols_p]
                candidate = None
                for col in prod_cols:
                    if col.lower().endswith('_id') and 'cust' in col.lower():
                        candidate = col
                        break
                if not candidate:
                    # look for any *_id in products that matches pk name of customer
                    for col in prod_cols:
                        if col.lower().endswith('_id'):
                            candidate = col
                            break
                if candidate and pk_c:
                    sql += f" JOIN \"{prod_table}\" p ON p.\"{candidate}\" = c.\"{pk_c}\""
                    used_tables.add('p')
                else:
                    # as fallback: CROSS JOIN
                    sql += f" LEFT JOIN \"{prod_table}\" p ON 1=0"  # no join - will result in no product info
    # Join countries - try to find link via exports table or product -> country
    if country_table:
        # check for direct fk from products to countries
        fk_pc = find_fk_by_target(conn, prod_table, country_table) if prod_table else None
        if fk_pc:
            if 'p' not in used_tables:
                # ensure p exists
                sql += f" JOIN \"{prod_table}\" p ON 1=0"
                used_tables.add('p')
            sql += f" JOIN \"{country_table}\" co ON p.\"{fk_pc['from']}\" = co.\"{fk_pc['to']}\""
            used_tables.add('co')
        else:
            # look for an exports-like table connecting prod and country
            all_tables = get_tables(conn)
            exports_table = pick_table(all_tables, ['export','exports','shipment','shipments','shipment','order','orders','sales'])
            joined = False
            if exports_table and exports_table not in (cust_table, prod_table, country_table):
                # check if it links products and countries and customers
                ex_cols = table_info(conn, exports_table)
                ex_cols_names = [c['name'].lower() for c in ex_cols]
                has_prod_id = any('product' in n or n.endswith('_id') and 'prod' in n for n in ex_cols_names)
                has_country_id = any('country' in n or n.endswith('_id') and 'country' in n for n in ex_cols_names)
                # try to join: c -> p -> exports -> country OR c -> exports -> product -> country
                # prefer path: p -> exports -> country
                prod_fk = None
                co_fk = None
                # find columns in exports that look like product_id/country_id/customer_id
                prod_col = find_column_like(ex_cols, 'product')
                country_col = find_column_like(ex_cols, 'country')
                customer_col = find_column_like(ex_cols, 'cust') or find_column_like(ex_cols, 'client')
                if prod_col and country_col:
                    if 'p' not in used_tables:
                        # ensure p joined
                        if prod_table:
                            sql += f" JOIN \"{prod_table}\" p ON 1=0"
                            used_tables.add('p')
                    sql += f" JOIN \"{exports_table}\" e ON e.\"{prod_col}\" = p.\"{pk_p or 'id'}\""
                    sql += f" JOIN \"{country_table}\" co ON e.\"{country_col}\" = co.\"{pk_co or 'id'}\""
                    joined = True
            if not joined:
                # fallback: try direct heuristic column in products or customers pointing to country
                prod_cols = [c['name'] for c in cols_p] if cols_p else []
                country_col_in_prod = None
                for col in prod_cols:
                    if 'country' in col.lower() and col.lower().endswith('_id'):
                        country_col_in_prod = col
                        break
                if country_col_in_prod and 'p' in used_tables:
                    sql += f" JOIN \"{country_table}\" co ON p.\"{country_col_in_prod}\" = co.\"{pk_co or 'id'}\""
                else:
                    # can't link countries reliably; left join nothing
                    sql += f" LEFT JOIN \"{country_table}\" co ON 1=0"

    where_col = cust_name_col or pick_column_that_might_be_name(cols_c)
    where_clause = f"LOWER(c.\"{where_col}\") LIKE 'a%' AND LOWER(c.\"{where_col}\") LIKE '%or%'" if where_col else "1=0"
    q = "SELECT DISTINCT " + ", ".join(select_cols) + " " + sql + " WHERE " + where_clause + " ORDER BY customer_name;"
    return q

def pick_column_that_might_be_name(cols):
    # extra fallback: first text column
    for c in cols:
        t = (c.get('type') or '').lower()
        if 'char' in t or 'text' in t or t == '':
            return c['name']
    return cols[0]['name'] if cols else None

def print_rows(rows, cols):
    if not rows:
        print("No matching rows found.")
        return
    widths = [max(len(str(c)), max((len(str(r[i])) for r in rows), default=0)) for i, c in enumerate(cols)]
    hdr = " | ".join(c.ljust(widths[i]) for i, c in enumerate(cols))
    sep = "-+-".join('-' * widths[i] for i in range(len(cols)))
    print(hdr)
    print(sep)
    for r in rows:
        print(" | ".join(str(r[i]).ljust(widths[i]) for i in range(len(cols))))

def main(db_path):
    if not os.path.exists(db_path):
        print("DB file not found:", db_path)
        return
    conn = sqlite3.connect(db_path)
    conn.row_factory = None
    try:
        tables = get_tables(conn)
        if not tables:
            print("No tables found in DB.")
            return

        cust_table = pick_table(tables, ['customer', 'customers', 'client', 'clients'])
        prod_table = pick_table(tables, ['product', 'products', 'item', 'items'])
        country_table = pick_table(tables, ['country', 'countries', 'nation', 'nations'])

        print("Detected tables:")
        print("  customers:", cust_table)
        print("  products :", prod_table)
        print("  countries:", country_table)
        print()

        if not cust_table:
            print("No customer-like table detected. Available tables:")
            for t in tables: print("  -", t)
            return

        # Build query
        q = build_query(conn, cust_table, prod_table, country_table)
        print("Executing query:\n", q, "\n")
        cur = conn.execute(q)
        rows = cur.fetchall()
        cols = [d[0] for d in cur.description] if cur.description else []
        print_rows(rows, cols)
    finally:
        conn.close()

if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("Usage: python3 find_customers.py path/to/database.db")
        sys.exit(1)
    main(sys.argv[1])
