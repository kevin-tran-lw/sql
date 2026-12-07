USE StyleMaster;
GO

CREATE OR ALTER TRIGGER dbo.TR_OFFSHORE_DESIGN_ORDER_QUOTE_REQUEST_DELETE_PRICE_MAP
ON dbo.OFFSHORE_DESIGN_QUOTE_REQUEST
AFTER DELETE
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @orphans TABLE (
        priceBucketId INT PRIMARY KEY, 
        vendor VARCHAR(5), 
        designId VARCHAR(12)
    );

    INSERT INTO @orphans (priceBucketId, vendor, designId)
    SELECT DISTINCT d.priceBucketId, d.vendor, d.designId
    FROM deleted d
    WHERE d.[status] = 2
        AND d.priceBucketId IS NOT NULL
        AND NOT EXISTS (
            SELECT 1
            FROM dbo.OFFSHORE_DESIGN_QUOTE_REQUEST qr
            WHERE qr.priceBucketId = d.priceBucketId
        );

    DELETE p
    FROM dbo.OFFSHORE_DESIGN_PRICE p
    JOIN @orphans o ON o.priceBucketId = p.priceBucketId;

    DELETE pm
    FROM dbo.OFFSHORE_DESIGN_PRICE_MAP pm
    JOIN @orphans o
        ON o.priceBucketId = pm.priceBucketId
        AND o.vendor = pm.vendor
        AND o.designId = pm.designId
END;
GO