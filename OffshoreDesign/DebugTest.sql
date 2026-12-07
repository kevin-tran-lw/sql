DECLARE @orderNumb VARCHAR(6) = '187856'
DECLARE @designId VARCHAR(12) = 'PZAAY1000009';

DECLARE @designId2 VARCHAR(12) = 'PZAAZ0300008';

SELECT
    d.designId,
    COALESCE(iq.OnHandQuantity, 0) AS onHand,
    COALESCE(kz.quantity, 0) AS kzPending,
    COALESCE(fg.quantity, 0) AS fgAllocated,
    CAST(
        COALESCE(iq.OnHandQuantity, 0)
        - COALESCE(kz.quantity, 0)
        - COALESCE(fg.quantity, 0)
        AS INT
    ) AS available
FROM (
    VALUES 
        (@designId), 
        (@designId2)
) d(designId)
LEFT JOIN (
    SELECT
        ItemNumber,
        CAST(OnHandQuantity AS DECIMAL(18, 4)) AS OnHandQuantity
    FROM CRCDATA..INVENTORYQTY
) iq ON iq.ItemNumber = d.designId
OUTER APPLY (
    SELECT SUM(CAST(Expr1 AS DECIMAL(18, 4))) AS quantity
    FROM CRCDATA..KZ_PENDING_SUMM
    WHERE INV_NUMB = d.designId
) kz
OUTER APPLY (
    SELECT SUM(CAST(Expr1 AS DECIMAL(18, 4))) AS quantity
    FROM CRCDATA..FG_ALLOC
    WHERE ITEM_NUMB = d.designId
) fg;

SELECT *  FROM CRCDATA.DBO.FG42_NewPending WHERE item_numb = @designId2 AND orderNumb = @orderNumb ORDER BY allocDate DESC;
SELECT * FROM CRCDATA.DBO.fg42_newpending_history WHERE item_numb = @designId2 AND orderNumb = @orderNumb ORDER BY allocDate DESC; 

SELECT *  FROM CRCLOG.DBO.FG42_NewPending WHERE item_numb = @designId2 AND orderNumb = @orderNumb ORDER BY DEL_DATETIME ASC; 

