-- DESIGN_ORDERS.[status]: 1 To Be Ordered, 2 Ordered (claimed by a PO), 3 Received, 99 Merged.
-- Receiving a PO now moves its demand rows from 2 to 3 (ApproveOffshoreDesignOrderPO and the
-- trg_PO11_DateRcvd_OffshoreReceived trigger). This script moves demand received BEFORE that to 3 as well.
-- Safe for old code: it treats 2 and 3 alike. Run in StyleMaster. Safe to re-run: use it again after deploying the
-- code and trigger to catch designs received in between. Every run adds its rows to the snapshot table.

USE StyleMaster;
GO

-- 0) Checks. Nothing here should block a status change: expect no check constraints, no triggers on
--    DESIGN_ORDERS, and no foreign key that involves DESIGN_ORDER_STATUS.
SELECT 'FK' AS kind, name FROM sys.foreign_keys
WHERE referenced_object_id IN (OBJECT_ID('dbo.DESIGN_ORDER_STATUS'), OBJECT_ID('dbo.DESIGN_ORDERS'))
   OR parent_object_id = OBJECT_ID('dbo.DESIGN_ORDERS');
SELECT name, [definition] FROM sys.check_constraints WHERE parent_object_id = OBJECT_ID('dbo.DESIGN_ORDERS');
SELECT name FROM sys.triggers WHERE parent_id = OBJECT_ID('dbo.DESIGN_ORDERS');
SELECT * FROM dbo.DESIGN_ORDER_STATUS ORDER BY [status];
GO

-- 1) Lookup row, so a query that joins DESIGN_ORDER_STATUS without a status filter does not drop received rows.
--    Adjust the columns if the table has more than these two.
IF NOT EXISTS (SELECT 1 FROM dbo.DESIGN_ORDER_STATUS WHERE [status] = 3)
    INSERT INTO dbo.DESIGN_ORDER_STATUS ([status], [description]) VALUES (3, 'Received');
GO

-- 2) Preview: ordered demand whose design is already RECEIVED on its PO (latest status wins).
SELECT demand.id, demand.po, demand.design, demand.orderType
FROM dbo.DESIGN_ORDERS demand
CROSS APPLY (
    SELECT TOP (1) tl.[status]
    FROM dbo.OFFSHORE_DESIGN_STATUS_TIMELINE tl
    WHERE tl.po = demand.po AND tl.designId = demand.design
    ORDER BY tl.id DESC, tl.createdAt DESC
) latest
WHERE demand.[status] = 2
  AND NULLIF(LTRIM(RTRIM(demand.po)), '') IS NOT NULL
  AND latest.[status] = 'RECEIVED'
ORDER BY demand.po, demand.design, demand.id;

-- Rows still at 2 whose latest status is anything else are not changed by this script. Look at these if a
-- PO should be closed but its demand is not: expected statuses are REQUESTED, ACCEPTED, SENT and CANCELLED.
SELECT latest.[status] AS latestStatus, COUNT(*) AS demandRows
FROM dbo.DESIGN_ORDERS demand
OUTER APPLY (
    SELECT TOP (1) tl.[status]
    FROM dbo.OFFSHORE_DESIGN_STATUS_TIMELINE tl
    WHERE tl.po = demand.po AND tl.designId = demand.design
    ORDER BY tl.id DESC, tl.createdAt DESC
) latest
WHERE demand.[status] = 2
  AND NULLIF(LTRIM(RTRIM(demand.po)), '') IS NOT NULL
GROUP BY latest.[status]
ORDER BY demandRows DESC;
GO

-- 3) Backfill. Rows are saved in DESIGN_ORDERS_STATUS3_BACKFILL first, and the update must change exactly
--    the rows saved or everything rolls back.
SET XACT_ABORT ON;

IF OBJECT_ID('dbo.DESIGN_ORDERS_STATUS3_BACKFILL') IS NULL
    CREATE TABLE dbo.DESIGN_ORDERS_STATUS3_BACKFILL (
        id           BIGINT    NOT NULL,
        backfilledAt DATETIME2 NOT NULL DEFAULT SYSDATETIME()
    );

DECLARE @batch TABLE (id BIGINT NOT NULL PRIMARY KEY);
DECLARE @expected INT, @updated INT;

BEGIN TRANSACTION;

INSERT INTO @batch (id)
SELECT demand.id
FROM dbo.DESIGN_ORDERS demand WITH (UPDLOCK, HOLDLOCK)
CROSS APPLY (
    SELECT TOP (1) tl.[status]
    FROM dbo.OFFSHORE_DESIGN_STATUS_TIMELINE tl
    WHERE tl.po = demand.po AND tl.designId = demand.design
    ORDER BY tl.id DESC, tl.createdAt DESC
) latest
WHERE demand.[status] = 2
  AND NULLIF(LTRIM(RTRIM(demand.po)), '') IS NOT NULL
  AND latest.[status] = 'RECEIVED';
SET @expected = @@ROWCOUNT;

INSERT INTO dbo.DESIGN_ORDERS_STATUS3_BACKFILL (id) SELECT id FROM @batch;

UPDATE demand
SET demand.[status] = 3
FROM dbo.DESIGN_ORDERS demand
JOIN @batch b ON b.id = demand.id
WHERE demand.[status] = 2;
SET @updated = @@ROWCOUNT;

IF @updated <> @expected
BEGIN
    ROLLBACK TRANSACTION;
    THROW 50001, 'The rows updated did not match the rows selected; rolled back.', 1;
END;

COMMIT TRANSACTION;
SELECT @updated AS demandRowsMovedToReceived;
GO

-- Rollback (moves every backfilled row back to Ordered; only rows still at 3 change):
-- UPDATE d SET d.[status] = 2
-- FROM dbo.DESIGN_ORDERS d JOIN dbo.DESIGN_ORDERS_STATUS3_BACKFILL b ON b.id = d.id
-- WHERE d.[status] = 3;

-- Cleanup, once the backfill is accepted and the code and trigger are deployed:
-- DROP TABLE dbo.DESIGN_ORDERS_STATUS3_BACKFILL;
