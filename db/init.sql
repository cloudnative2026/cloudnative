-- Runs once, when the db volume is first created: one database per service, named like prod.
CREATE DATABASE catalog_db;
CREATE DATABASE orders_db;
CREATE DATABASE audit_db;
CREATE DATABASE report_db;
GRANT ALL PRIVILEGES ON catalog_db.* TO 'myuser'@'%';
GRANT ALL PRIVILEGES ON orders_db.* TO 'myuser'@'%';
GRANT ALL PRIVILEGES ON audit_db.* TO 'myuser'@'%';
GRANT ALL PRIVILEGES ON report_db.* TO 'myuser'@'%';
