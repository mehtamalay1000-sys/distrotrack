import sys
from reportlab.lib.pagesizes import A4, landscape
from reportlab.pdfgen import canvas

rows = [
(1,"C000727781","MATOSHREE KIRANA","A375513557",363.64,-15.59,17.40,365.45,365),
(2,"C000727633","DEEPAK KIRANA","A375513558",2203.93,-57.26,107.30,2253.97,2254),
(3,"C000727802","SWAMI SAMARTH KIRANA","A375513559",3634.63,-83.63,177.56,3728.56,3729),
(4,"C001697169","ANIRUDDHA KIRANA","A375513560",891.78,-43.72,42.42,890.48,890),
(5,"C000727789","SHIVBHANDAR KIRANA","A375513561",3980.95,-45.32,196.78,4132.41,4132),
(6,"C000727928","MAULI GENERAL (KAKA)","A375513562",207.79,-8.31,9.98,209.46,209),
(7,"C000727778","KHANDESHWAR KIRANA","A375513563",207.79,-8.31,9.98,209.46,209),
(8,"C000727782","VAIBHAV KIRANA","A375513564",207.79,-8.31,9.98,209.46,209),
(9,"C000727927","SHUBHAM GENERAL","A375513565",2661.15,-52.47,130.42,2739.10,2739),
(10,"C000727234","GANESH MEDICAL","A375513566",1184.42,-7.80,58.82,1235.44,1235),
(11,"C000727792","MAULI KIRANA","A375513567",190.48,-19.05,8.58,180.01,180),
(12,"C000727626","SUDARSHAN KIRANA","A375513568",5316.02,-121.73,259.72,5454.01,5454),
(13,"C000727919","RAVINDRA KIRANA","A375513569",190.48,-19.05,8.58,180.01,180),
(14,"C000727798","RAJENDRA KIRANA","A375513570",190.48,-19.05,8.58,180.01,180),
(15,"C000727918","SAISHRDHA KIRANA","A375513571",190.48,-19.05,8.58,180.01,180),
(16,"C000727916",["SAPTSHRUNGI GENERAL","STORES"],"A375513572",190.48,-19.05,8.58,180.01,180),
(17,"C000728073","CHOTHVE KIRANA","A375513573",6443.29,-151.34,314.58,6606.53,6607),
(18,"C000727630","ARIHANT MEDICAL","A375513574",597.40,-18.44,28.94,607.90,608),
(19,"C000727226","GURUMAULI KIRANA","A375513575",1246.76,-41.56,60.26,1265.46,1265),
(20,"C000728072",["GANESH KIRANA","[ BHAGWAT ]"],"A375513576",623.38,-29.08,29.72,624.02,624),
(21,"C000727248","TRIMURTI KIRANA","A375513577",3693.52,-29.60,183.20,3847.12,3847),
(22,"C000727201","OM SAI MEDICAL","A375513578",1195.67,-35.10,58.04,1218.61,1219),
(23,"C000727507","ROSHANI KIRANA","A375513579",4399.68,-55.42,217.20,4561.46,4561),
(24,"C000727445","SWAMI SAMARTH MEDICAL","A375513580",2242.86,-40.52,110.16,2312.50,2313),
]
variant = sys.argv[1]   # A = every cell on the same baseline; B = wrapped names centred around the other cells (as in the photo)
c = canvas.Canvas(f"picklist_{variant}.pdf", pagesize=landscape(A4))
W,H = landscape(A4)
c.setFont("Helvetica", 7)
c.drawString(300, H-30, "SANGHAVI TRADERS"); c.drawString(290, H-42, "Picking List - Original")
c.drawString(30, H-42, "Page 2 of 2"); c.drawString(600, H-36, "Billing Date: 18.12.2025")
c.drawString(30, H-70, "List of invoice with reference")
X = dict(sr=30, rep=48, cust=108, name=170, inv=300, gross=355, scheme=392, stock=428, tax=458, net=494, nps=535, ret=565, pay=605)
hdr = H-95
c.drawString(X['sr'],hdr,"Sr No."); c.drawString(X['rep'],hdr,"SalesRep"); c.drawString(X['cust'],hdr,"Customer No."); c.drawString(X['name'],hdr,"Name")
c.drawString(X['inv'],hdr,"Invoice No."); c.drawString(X['gross'],hdr,"Gross Value"); c.drawString(X['net'],hdr,"Net Amnt."); c.drawString(X['pay'],hdr,"Net Payable")
y = hdr - 20
pitch = 17
for sr,cust,name,inv,gross,scheme,tax,netamt,pay in rows:
    cells = [(X['sr'],str(sr)),(X['rep'],"S000002880"),(X['cust'],cust),(X['inv'],inv),(X['gross'],f"{gross:.2f}"),
             (X['scheme'],f"{scheme:.2f}"),(X['stock'],"0.00"),(X['tax'],f"{tax:.2f}"),(X['net'],f"{netamt:.2f}"),
             (X['nps'],"0.00"),(X['ret'],"0.00"),(X['pay'],f"{pay:.2f}")]
    for x,t in cells: c.drawString(x, y, t)
    if isinstance(name, list) and variant == "C":
        c.drawString(X['name'], y, " ".join(name))
    elif isinstance(name, list):
        if variant == "A":
            c.drawString(X['name'], y, name[0]); c.drawString(X['name'], y-8, name[1])
        else:
            c.drawString(X['name'], y+4, name[0]); c.drawString(X['name'], y-4, name[1])
    else:
        c.drawString(X['name'], y, name)
    y -= pitch
c.drawString(X['inv'], y, "Total:"); c.drawString(X['gross'], y, "42254.85"); c.drawString(X['scheme'], y, "- 948.76"); c.drawString(X['stock'], y, "0.00")
c.drawString(X['tax'], y, "2065.36"); c.drawString(X['net'], y, "43371.45"); c.drawString(X['nps'], y, "0.00"); c.drawString(X['ret'], y, "0.00"); c.drawString(X['pay'], y, "43369.00")
c.drawString(30, y-14, "Pick List Number : W037P4515 SalesRep : BALU MURTADAK Route: VAN KOTUL - 1,VAN KOTUL - 2")
c.save()
