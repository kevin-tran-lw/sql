/*
    Adds the PRE_PRODUCTION demand type (DESIGN_ORDERS.orderType = 5).

    CheckOffShoreDesignOrder3 creates PRE_PRODUCTION demand for the Offshore designs of a pre-production
    order (an order with an open ORDER_PRE_PROD_HDR). It never merges with ORDER demand, is excluded
    from To Be Ordered and PO creation, and is retired (status 99) when the design's pre-production
    Sample Request is approved or cancelled.

    Run before deploying CheckOffShoreDesignOrder3.sql. Check the preview first: confirm the table's
    columns match the insert and that id 5 is not already used.
*/

-- 1. Preview the existing demand types.
SELECT *
FROM dbo.DESIGN_ORDERS_TYPE
ORDER BY id;
GO

-- 2. Add the type if it is missing.
IF NOT EXISTS (SELECT 1 FROM dbo.DESIGN_ORDERS_TYPE WHERE id = 5)
    INSERT INTO dbo.DESIGN_ORDERS_TYPE (id, [type])
    VALUES (5, 'PRE_PRODUCTION');
GO

-- 3. Verify.
SELECT *
FROM dbo.DESIGN_ORDERS_TYPE
WHERE id = 5;
GO
