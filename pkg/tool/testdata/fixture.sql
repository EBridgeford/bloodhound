-- A made database with the tables of docs/profiler-design.md: r1, r2 and r3, r4 are two groups of one program.
CREATE TABLE runs(run TEXT, command TEXT, wall_ns INTEGER, exit_code INTEGER, signal INTEGER, processes INTEGER, threads INTEGER, running_ns INTEGER, program_ns INTEGER, kernel_ns INTEGER, pushed_off_ns INTEGER, blocked_ns INTEGER, samples INTEGER, sampler TEXT, instructions INTEGER, cycles INTEGER, cache_misses INTEGER, branch_misses INTEGER, page_faults INTEGER, read_calls INTEGER, read_bytes INTEGER, write_calls INTEGER, write_bytes INTEGER, futex_traced REAL, short_threads INTEGER, short_threads_ns INTEGER, short_threads_samples INTEGER, lost_records INTEGER, lost_call_records INTEGER, own_cpu_ns INTEGER, est_cost_ns INTEGER, complete INTEGER, alloc_count INTEGER, alloc_count_range INTEGER, alloc_bytes INTEGER, alloc_bytes_range INTEGER, alloc_windows INTEGER);
CREATE TABLE allocs(run TEXT, function TEXT, count INTEGER, total_count INTEGER, count_range INTEGER, total_count_range INTEGER, bytes INTEGER, total_bytes INTEGER, bytes_range INTEGER, total_bytes_range INTEGER, count_share REAL, total_count_share REAL, count_share_range REAL, total_count_share_range REAL, bytes_share REAL, total_bytes_share REAL, bytes_share_range REAL, total_bytes_share_range REAL, size_range REAL, seen TEXT);
CREATE TABLE functions(id TEXT, name TEXT, file TEXT, line INTEGER, module TEXT);
CREATE TABLE cpu(run TEXT, function TEXT, self_samples INTEGER, total_samples INTEGER, self_share REAL, total_share REAL, self_ns INTEGER, total_ns INTEGER);
CREATE TABLE lines(run TEXT, function TEXT, file TEXT, line INTEGER, samples INTEGER, share REAL);
CREATE TABLE waits(id TEXT, call TEXT, place TEXT);
CREATE TABLE wait_times(run TEXT, wait TEXT, count INTEGER, total_ns INTEGER, max_ns INTEGER, stack_is TEXT);
CREATE TABLE wait_lengths(run TEXT, wait TEXT, from_ns INTEGER, to_ns INTEGER, count INTEGER, total_ns INTEGER);
CREATE TABLE calls(run TEXT, call TEXT, function TEXT, count INTEGER, total_ns INTEGER, blocked_ns INTEGER, counted TEXT);
CREATE TABLE threads(run TEXT, id TEXT, tid INTEGER, process TEXT, name TEXT, start_ns INTEGER, end_ns INTEGER, running_ns INTEGER, pushed_off_ns INTEGER, blocked_ns INTEGER, samples INTEGER);
CREATE TABLE processes(run TEXT, id TEXT, pid INTEGER, parent TEXT, name TEXT, command TEXT, start_ns INTEGER, end_ns INTEGER, threads INTEGER, running_ns INTEGER);
CREATE TABLE slowest(run TEXT, wait TEXT, t_ns INTEGER, thread TEXT, dur_ns INTEGER, stack_is TEXT);
CREATE TABLE stacks(run TEXT, id TEXT, function TEXT, wait TEXT, kind TEXT, call TEXT, count INTEGER, total_ns INTEGER, path TEXT);
CREATE TABLE events(run TEXT, t_ns INTEGER, thread TEXT, kind TEXT, dur_ns INTEGER, function TEXT, wait TEXT, stack TEXT);
CREATE TABLE reductions(run TEXT, from_ns INTEGER, to_ns INTEGER, what TEXT, detail TEXT);

INSERT INTO runs VALUES
('r1','jobq 8',1200000000,0,NULL,1,3,2000000000,1500000000,500000000,10000000,900000000,1500,'precise (AMD IBS)',5000000000,3000000000,1000000,200000,4000,120,48000,30,2000,1.0,0,0,0,0,0,9000000,30000000,1,NULL,NULL,NULL,NULL,NULL),
('r2','jobq 8',1220000000,0,NULL,1,3,2020000000,1510000000,510000000,11000000,905000000,1510,'precise (AMD IBS)',5010000000,3010000000,1010000,201000,4000,120,48000,30,2000,1.0,0,0,0,0,0,9000000,30000000,1,NULL,NULL,NULL,NULL,NULL),
('r3','jobq 8',1900000000,0,NULL,1,3,2700000000,2200000000,500000000,10000000,1900000000,2200,'precise (AMD IBS)',9000000000,6000000000,1000000,200000,4000,120,48000,30,2000,0.62,2,3000000,0,0,0,9000000,30000000,1,NULL,NULL,NULL,NULL,NULL),
('r4','jobq 8',1950000000,0,NULL,1,3,2750000000,2240000000,510000000,11000000,1950000000,2240,'precise (AMD IBS)',9100000000,6100000000,1010000,201000,4000,120,48000,30,2000,0.62,2,3000000,0,0,0,9000000,30000000,1,NULL,NULL,NULL,NULL,NULL);

INSERT INTO functions VALUES
('f1','jobq::parse_row','/x/jobq/src/csv.rs',210,'jobq'),
('f2','jobq::hash_key','/x/jobq/src/map.rs',77,'jobq'),
('f3','jobq::main','/x/jobq/src/main.rs',19,'jobq'),
('f4','core::iter::next','/rustc/abc/library/core/src/iter.rs',5,'jobq'),
('f5','jobq::pop','/x/jobq/src/queue.rs',40,'jobq'),
('f6','jobq::worker','/x/jobq/src/main.rs',50,'jobq');

INSERT INTO cpu VALUES
('r1','f1',900,900,0.60,0.60,900000000,900000000),
('r1','f2',450,450,0.30,0.30,450000000,450000000),
('r1','f4',150,150,0.10,0.10,150000000,150000000),
('r1','f3',0,1500,0.0,1.0,0,1500000000),
('r2','f1',906,906,0.60,0.60,906000000,906000000),
('r2','f2',453,453,0.30,0.30,453000000,453000000),
('r2','f4',151,151,0.10,0.10,151000000,151000000),
('r2','f3',0,1510,0.0,1.0,0,1510000000),
('r3','f1',1600,1600,0.727,0.727,1599400000,1599400000),
('r3','f2',450,450,0.205,0.205,451000000,451000000),
('r3','f4',150,150,0.068,0.068,149600000,149600000),
('r3','f3',0,2200,0.0,1.0,0,2200000000),
('r4','f1',1640,1640,0.732,0.732,1639700000,1639700000),
('r4','f2',450,450,0.201,0.201,450200000,450200000),
('r4','f4',150,150,0.067,0.067,150100000,150100000),
('r4','f3',0,2240,0.0,1.0,0,2240000000);

INSERT INTO lines VALUES
('r1','f1','/x/jobq/src/csv.rs',212,600,0.40),
('r1','f1','/x/jobq/src/csv.rs',215,300,0.20);

INSERT INTO waits VALUES ('w1','futex','jobq::pop < jobq::worker'),('w2','not known','jobq::main');
INSERT INTO wait_times VALUES
('r1','w1',300,800000000,30000000,'exact'),('r1','w2',4,100000000,60000000,'last sample before'),
('r2','w1',302,805000000,31000000,'exact'),('r2','w2',4,100000000,60000000,'last sample before'),
('r3','w1',900,1800000000,90000000,'exact'),('r3','w2',4,100000000,60000000,'last sample before'),
('r4','w1',910,1850000000,91000000,'exact'),('r4','w2',4,100000000,60000000,'last sample before');
INSERT INTO wait_lengths VALUES ('r1','w1',1048576,2097152,280,400000000),('r1','w1',16777216,33554432,20,400000000);
INSERT INTO calls VALUES
('r1','futex','f5',600,9000000,6000000,'exact'),('r2','futex','f5',604,9100000,6000000,'exact'),
('r3','futex','f5',1800,27000000,18000000,'partial'),('r4','futex','f5',1820,27500000,18000000,'partial');

INSERT INTO threads VALUES
('r1','t1',100,'p1','jobq',0,1200000000,100000000,0,100000000,10),
('r1','t2',101,'p1','worker',1000000,1100000000,950000000,5000000,400000000,745),
('r1','t3',102,'p1','worker',1000000,1100000000,950000000,5000000,400000000,745);
INSERT INTO processes VALUES ('r1','p1',100,NULL,'jobq','jobq 8',0,1200000000,3,2000000000);

INSERT INTO stacks VALUES
('r1','s1','f1',NULL,'sample',NULL,900,900000000,'jobq::main > jobq::worker > jobq::parse_row'),
('r1','s2','f2',NULL,'sample',NULL,450,450000000,'jobq::main > jobq::worker > jobq::parse_row_helper > jobq::hash_key'),
('r1','s3','f5','w1','blocked','futex',300,800000000,'jobq::main > jobq::worker > jobq::pop'),
('r1','s4','f3','w2','blocked',NULL,4,100000000,'jobq::main');

INSERT INTO events VALUES
('r1',1000000,'t1','start',0,NULL,NULL,NULL),
('r1',10000000,'t2','sample',0,'f1',NULL,'s1'),
('r1',11000000,'t2','sample',0,'f1',NULL,'s1'),
('r1',12000000,'t2','sample',0,'f2',NULL,'s2'),
('r1',50000000,'t2','blocked',30000000,'f5','w1','s3'),
('r1',55000000,'t3','sample',0,'f1',NULL,'s1'),
('r1',60000000,'t3','pushed off CPU',2000000,'f1',NULL,'s1'),
('r1',65000000,'t1','blocked',60000000,'f3','w2','s4'),
('r1',90000000,'t3','blocked',5000000,'f5','w1','s3');

INSERT INTO slowest VALUES
('r1','w2',65000000,'t1',60000000,'last sample before'),
('r1','w1',50000000,'t2',30000000,'exact'),
('r1','w1',90000000,'t3',5000000,'exact');

-- How the waits of r1 at w1 ended; r2, r3 and r4 are as saved before there were these rows. formats holds the
-- format of a run's totals where it is not the current one.
CREATE TABLE formats(run TEXT, v INTEGER);
CREATE TABLE wakes(run TEXT, wait TEXT, how TEXT, function TEXT, place TEXT, lock TEXT, count INTEGER, total_ns INTEGER, max_ns INTEGER);
CREATE TABLE locks(run TEXT, id TEXT, process TEXT, name TEXT, address TEXT, waits INTEGER, total_ns INTEGER);
ALTER TABLE events ADD COLUMN how TEXT;
ALTER TABLE events ADD COLUMN woken_by TEXT;
ALTER TABLE events ADD COLUMN woken_at INTEGER;
ALTER TABLE events ADD COLUMN waker_function TEXT;
ALTER TABLE events ADD COLUMN lock TEXT;
ALTER TABLE events ADD COLUMN pipe_closed_by TEXT;

INSERT INTO functions VALUES ('f7','jobq::push','/x/jobq/src/queue.rs',20,'jobq');

INSERT INTO wakes VALUES
('r1','w1','thread','f7','jobq::push < jobq::main','k1',200,600000000,30000000),
('r1','w1','thread','f7','jobq::push < jobq::worker','k2',10,20000000,5000000),
('r1','w1','thread','f6','jobq::worker','k3',8,10000000,4000000),
('r1','w1','timeout',NULL,NULL,'k1',5,50000000,10000000),
('r1','w1','signal',NULL,NULL,'k4',1,1000000,1000000),
('r1','w1','one of several',NULL,NULL,'k1',50,60000000,5000000),
('r1','w1','not traced',NULL,NULL,NULL,20,30000000,5000000);
INSERT INTO locks VALUES
('r1','k1','p1','jobq::QUEUE+8','0x55d000001008',255,710000000),
('r1','k2','p1',NULL,'0x7f3a00001000',10,20000000),
('r1','k3','p1','jobq::DONE','0x55d000001040',8,10000000),
('r1','k4','p1',NULL,'0x7f3a00002000',1,1000000);

-- t3 woke t2's longest wait, and was off the CPU for part of it
UPDATE events SET how='thread', woken_by='t3', woken_at=79000000, waker_function='f7', lock='k1' WHERE run='r1' AND t_ns=50000000;
UPDATE events SET how='timeout', lock='k1' WHERE run='r1' AND t_ns=90000000;
ALTER TABLE runs ADD COLUMN peak_rss INTEGER;
ALTER TABLE processes ADD COLUMN peak_rss INTEGER;
CREATE TABLE faults(run TEXT, function TEXT, own INTEGER, total INTEGER, own_share REAL, total_share REAL, counted TEXT, own_range REAL, total_range REAL);
CREATE TABLE memory(run TEXT, process TEXT, t_ns INTEGER, resident_bytes INTEGER);
